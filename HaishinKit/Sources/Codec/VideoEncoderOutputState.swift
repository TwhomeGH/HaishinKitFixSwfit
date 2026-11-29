import Foundation

/// VT 編碼器輸出狀態機，每個 VT session 一個實例。
///
/// 核心不變式：**「請求 keyframe」不等於「keyframe 成功」**。`forceKeyFrame`
/// 只是對 VT 下一個請求；真正的確認必須是 VT callback 交回一個合法 sync sample，
/// 且被 continuation 接受（yield == .enqueued）。因此：
/// - 在確認成功之前 `waitingForKeyFrame` 維持 true，任何 P 幀都不放行；
/// - encode 非同步失敗（status != noErr）或 VT 丟棄幀 → 回到等 keyframe；
/// - session 被替換或輸出佇列作廢 → `invalidate()`，避免舊 session 的 callback
///   （VT 可能在 session 已替換後才回來）污染新 session 或任何 consumer。
///
/// 併發：VT callback 跑在 VT 自己的執行緒，可能與 actor 上的讀取交錯，故所有狀態
/// 由 NSLock 保護；且**絕不在 VT callback 內取 OutgoingStream 的鎖**，避免死鎖。
final class VideoEncoderOutputState: @unchecked Sendable {
    private let lock = NSLock()
    private let timingSession = UUID()

    /// 成功回呼時保存捕捉自同一次 VT 提交的數值；舊 session 回呼不污染新觀測。
    func recordTiming(inputPTS: Double, outputPTS: Double, outputDTS: Double?,
                      submitted: Double, completed: Double, trace: VideoFrameTrace? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard active else { return }
        diagnostics.recordEncoderTiming(VideoEncoderTimingSample(session: timingSession,
            inputPTS: inputPTS, outputPTS: outputPTS, outputDTS: outputDTS,
            submitted: submitted, completed: completed, trace: trace))
    }

    private let diagnostics: VideoPipelineEventTracker
    init(diagnostics: VideoPipelineEventTracker = VideoPipelineEventTracker()) {
        self.diagnostics = diagnostics
    }
    func submitted() { diagnostics.record(.encoderSubmitted) }
    func callback() {
        lock.lock(); defer { lock.unlock() }
        if active { diagnostics.record(.encoderCallback) }
    }
    /// false = 此 state 已作廢（session 被替換 / 停止），之後所有 callback 直接忽略。
    private var active = true
    /// true = 正在等一個「已確認」的 keyframe；確認前不放行任何 P 幀。
    private var waitingForKeyFrame = true
    /// 最後一個確認成功（被 continuation 接受）的 keyframe PTS（秒）。
    private var lastKeyFrameSeconds: Double?
    /// 最後一次觀察到的輸入 PTS（秒）；用於偵測來源時間軸重建。
    private var lastObservedSeconds: Double?
    /// 尚未被確認的 keyframe 請求 PTS；避免同一邊界連續送出多個 ForceKeyFrame。
    private var pendingKeyFrameRequestSeconds: Double?
    /// 等待過久仍沒有 keyframe 回呼時，允許重新請求；不是每個 frame 都重送。
    private let keyFrameRequestRetrySeconds = 0.5
    /// 週期性 keyframe 的「手動請求」要晚於設定間隔才觸發。
    /// VideoToolbox 自己會依 `MaxKeyFrameIntervalDuration` 產生 keyframe；若我們
    /// 在同一秒也呼叫 `forceKeyFrame`，callback 尚未更新 `lastKeyFrameSeconds`，
    /// 就會在同一個邊界多打一顆 IDR。保留這段寬限，讓 VT 先交回影格；只有 VT
    /// 真的漏掉時，手動請求才作為 fallback。
    private let keyFrameFallbackGraceSeconds = 0.5
    /// encode 非同步失敗碼。一旦寫入就持續失敗，直到 owner 換掉 session 為止。
    private var failure: Int32?

    /// 作廢此 state：舊 session 的 callback 之後一律被忽略。
    func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        active = false
        pendingKeyFrameRequestSeconds = nil
        diagnostics.clearEncoderTiming(session: timingSession)
    }

    /// VT callback 回報非同步 encode 失敗：標記失敗並回到等 keyframe。
    /// 只有仍有效的 session 首次失敗回 true，讓呼叫端記錄一次；舊回呼不誤報。
    @discardableResult
    func recordFailure(_ status: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return false }
        let firstFailure = failure == nil
        diagnostics.record(.encoderFailure, errorCode: status)
        failure = status
        waitingForKeyFrame = true
        pendingKeyFrameRequestSeconds = nil
        return firstFailure
    }

    /// 取得失敗碼（不消費、不清除）。刻意保留失敗到 owner 換 session：在這次讀取
    /// 與 invalidate 之間仍可能有並行 callback 想被放行，失敗必須持續擋住它們。
    func takeFailure() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }

    /// VT 丟棄了這一幀：視為 GOP 斷點，回到等 keyframe。
    func dropped() {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return }
        diagnostics.record(.encoderDropped)
        waitingForKeyFrame = true
        pendingKeyFrameRequestSeconds = nil
    }

    /// 是否該對這顆 frame 下 `forceKeyFrame`。工作階段一開始（或 GOP 斷點後）
    /// 必為 true；之後只有距上次「已確認」keyframe 超過 `interval` 才再要求。
    /// 週期性請求另外加上 fallback 寬限，避免和 VT 內建 interval 在同一個邊界
    /// 各產生一顆 IDR。
    /// `interval <= 0`（停用週期 keyframe）時仍會要求啟動時的第一顆。
    func shouldForceKeyFrame(at seconds: Double, interval: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return false }
        if let lastObservedSeconds, seconds < lastObservedSeconds - 1 {
            // 來源 PTS 重建（倒退超過 1 秒）：舊的 GOP 基準已失效，重新要求
            // 一顆 sync frame，避免 keyframe cadence 卡在錯誤的時間軸。
            waitingForKeyFrame = true
            lastKeyFrameSeconds = nil
            pendingKeyFrameRequestSeconds = nil
            diagnostics.record(.encoderPTSReset)
        }
        lastObservedSeconds = seconds
        // ForceKeyFrame 是逐幀屬性；如果上一顆請求還沒被 callback 確認，
        // 不能對後續每一顆 frame 再送一次。否則 VT 佇列內 2–3 顆 frame
        // 都會變成 IDR，正好形成每邊界 16ms 間隔的多個關鍵影格。
        if let requested = pendingKeyFrameRequestSeconds {
            guard seconds - requested >= keyFrameRequestRetrySeconds else {
                return false
            }
            // 超過重試窗口仍沒有回呼（例如請求未被硬體接受），才允許重送一次。
        }
        if waitingForKeyFrame {
            pendingKeyFrameRequestSeconds = seconds
            return true
        }
        guard interval > 0, let lastKeyFrameSeconds else { return false }
        guard seconds - lastKeyFrameSeconds >= interval + keyFrameFallbackGraceSeconds else { return false }
        pendingKeyFrameRequestSeconds = seconds
        return true
    }

    /// 把一個 VT 輸出交給 consumer。只有當此 state 仍 active、沒有失敗、且
    /// （正在等 keyframe 時）這顆確實是 keyframe，才呼叫 `yield`。
    /// `yield` 回傳 false（continuation 已終止 / 緩衝滿）→ 視同丟棄，回到等
    /// keyframe。成功且為 keyframe 才更新 `lastKeyFrameSeconds` 並解除等待。
    func deliver(isKeyFrame: Bool, seconds: Double, yield: () -> Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard active, failure == nil else { return }
        guard !waitingForKeyFrame || isKeyFrame else {
            diagnostics.record(.encoderKeyFrameSuppressed)
            return
        }
        guard yield() else {
            diagnostics.record(.encoderYieldRejected)
            waitingForKeyFrame = true
            pendingKeyFrameRequestSeconds = nil
            return
        }
        diagnostics.record(.encoderDelivered)
        if isKeyFrame {
            diagnostics.record(.encoderKeyFrame)
            lastKeyFrameSeconds = seconds
            waitingForKeyFrame = false
            pendingKeyFrameRequestSeconds = nil
        }
    }
}
