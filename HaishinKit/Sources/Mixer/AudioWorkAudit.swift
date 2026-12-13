import Foundation

/// 音訊工作純量審計；不持有 buffer、不改變處理順序。鎖不跨越轉換、渲染或日誌呼叫。
/// 最多追蹤 512 筆等待時間；超出仍累計工作數與音訊秒數，並明示追蹤缺口。
final class AudioWorkAudit: @unchecked Sendable {
    struct Ticket: Sendable {
        let id: UInt64
        let enqueued: Double
        let duration: Double
    }
    private let lock = NSLock()
    private let id = UUID().uuidString
    private var sequence: UInt64 = 0
    private var pending = 0
    private var pendingSeconds = 0.0
    private var peakPending = 0
    private var tracked: [UInt64: Double] = [:]
    private var trackingMisses: UInt64 = 0
    private var runningSince: Double?
    private var maxWait = 0.0
    private var maxProcess = 0.0
    private var unknownDuration: UInt64 = 0
    private var skippedBlocks: UInt64 = 0
    private var lastRenderError = "none"
    private var renderErrors: UInt64 = 0
    private var noProgress: UInt64 = 0
    private var maxCatchupFrames: Int64 = 0
    private var clockChanges: UInt64 = 0
    private var clockDetail = "none"
    private var clockRewindPrevented: UInt64 = 0
    private var clockRewindDetail = "none"
    private var requested: UInt64 = 0
    private var applied: UInt64 = 0
    private var requestedSettings = "unknown"
    private var appliedSettings = "unknown"
    private var lastReport: Double?
    private var reportedAnomaly = false

    /// 在工作入列前呼叫；duration 為來源音訊秒數，不是 wall-clock 等待時間。
    func enqueue(duration: Double, now: Double = ProcessInfo.processInfo.systemUptime) -> Ticket {
        lock.lock(); defer { lock.unlock() }
        sequence &+= 1
        if !duration.isFinite || duration < 0 { unknownDuration &+= 1 }
        let seconds = duration.isFinite && duration >= 0 ? duration : 0
        pending += 1
        pendingSeconds += seconds
        peakPending = max(peakPending, pending)
        if tracked.count < 512 { tracked[sequence] = now } else { trackingMisses &+= 1 }
        return Ticket(id: sequence, enqueued: now, duration: seconds)
    }

    func begin(_ ticket: Ticket, now: Double = ProcessInfo.processInfo.systemUptime) {
        lock.lock(); defer { lock.unlock() }
        pending -= 1
        pendingSeconds = max(0, pendingSeconds - ticket.duration)
        tracked[ticket.id] = nil
        maxWait = max(maxWait, now - ticket.enqueued)
        runningSince = now
    }

    func finish(now: Double = ProcessInfo.processInfo.systemUptime) {
        lock.lock(); defer { lock.unlock() }
        if let runningSince { maxProcess = max(maxProcess, now - runningSince) }
        runningSince = nil
    }

    /// 記錄每次 render 結果；失敗後不改變原有播放頭或重試行為。
    func rendered(failed: Bool, progressed: Bool, error: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        if failed { renderErrors &+= 1 }
        if let error { lastRenderError = String(error.prefix(256)).replacingOccurrences(of: "\n", with: " ") }
        if !progressed { noProgress &+= 1 }
    }

    func skipped() {
        lock.lock(); defer { lock.unlock() }
        skippedBlocks &+= 1
    }

    func catchup(frames: Int64) {
        lock.lock(); defer { lock.unlock() }
        maxCatchupFrames = max(maxCatchupFrames, frames)
    }

    func clockChanged(from: UInt8, to: UInt8, delta: Int64, reason: String) {
        lock.lock(); defer { lock.unlock() }
        clockChanges &+= 1
        clockDetail = "from=\(from),to=\(to),deltaFrames=\(delta),reason=\(reason)"
    }

    /// 記錄一次「新時鐘位置在播放頭後方，因此拒絕倒退」的決策。
    func noteClockRewindPrevented(from: UInt8, to: UInt8, current: Int64,
                                   incoming: Int64, reason: String) {
        lock.lock(); defer { lock.unlock() }
        clockRewindPrevented &+= 1
        clockRewindDetail = "from=\(from),to=\(to),current=\(current),incoming=\(incoming),reason=\(reason)"
    }

    /// 世代在設定 setter 的鎖內取得，與實際 queue 套用順序分開觀察。
    func requestSettings(_ summary: String) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        requested &+= 1
        requestedSettings = summary
        return requested
    }

    func appliedSettings(_ summary: String, generation: UInt64) {
        lock.lock(); defer { lock.unlock() }
        applied = generation
        appliedSettings = summary
    }

    /// 由獨立 queue 每秒讀取；首次異常於下一次 tick 回報，其後最多每 30 秒一筆。
    /// trackedOldestWait 是已追蹤等待的下界；背景暫停也會增加 wall-clock 時間。
    func report(now: Double = ProcessInfo.processInfo.systemUptime, force: Bool = false) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard sequence > 0 || requested > 0 else { return nil }
        let oldest = tracked.values.min().map { max(0, now - $0) } ?? 0
        let running = runningSince.map { max(0, now - $0) } ?? 0
        let anomaly = oldest >= 1 || running >= 1 || renderErrors > 0 || noProgress > 0
        let firstAnomaly = anomaly && !reportedAnomaly
        guard force || firstAnomaly || lastReport == nil || now - (lastReport ?? now) >= 30 else { return nil }
        lastReport = now
        reportedAnomaly = reportedAnomaly || anomaly
        return "mixer=\(id) event=\(firstAnomaly ? "firstAnomaly" : "summary") pending=\(pending) pendingAudioSeconds=\(pendingSeconds) peakPending=\(peakPending) trackedPending=\(tracked.count) trackingMisses=\(trackingMisses) trackedOldestWait=\(oldest) runningSeconds=\(running) maxWait=\(maxWait) maxProcess=\(maxProcess) renderErrors=\(renderErrors) noProgress=\(noProgress) maxCatchupFrames=\(maxCatchupFrames) clockChanges=\(clockChanges) clock{\(clockDetail)} clockRewindPrevented=\(clockRewindPrevented) clockRewind{\(clockRewindDetail)} settingsRequested=\(requested) settingsApplied=\(applied) requested{\(requestedSettings)} applied{\(appliedSettings)} skippedBlocks=\(skippedBlocks) unknownDuration=\(unknownDuration) lastRenderError{\(lastRenderError)} action=observeOnly"
    }
}
