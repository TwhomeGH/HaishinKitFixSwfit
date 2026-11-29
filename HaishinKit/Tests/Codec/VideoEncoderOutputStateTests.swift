import Foundation
import Testing
@testable import HaishinKit

/// 驗證 VideoEncoderOutputState 的核心不變式：
/// 「請求 keyframe ≠ keyframe 成功；失敗 / 丟幀要退回等 keyframe；
///   舊 session 的 callback 不得污染新 session」。
@Suite struct VideoEncoderOutputStateTests {
    /// 要求 keyframe 後，要等到「被接受的 keyframe」才解除等待；
    /// 但同一請求未確認前，不能對後續每顆 frame 重送 ForceKeyFrame。
    @Test func requestIsNotConfirmation() {
        let state = VideoEncoderOutputState()
        #expect(state.shouldForceKeyFrame(at: 1, interval: 2))
        #expect(!state.shouldForceKeyFrame(at: 1.1, interval: 2))
        var delivered = 0
        state.deliver(isKeyFrame: false, seconds: 1.1) { delivered += 1; return true }
        #expect(delivered == 0)
        state.deliver(isKeyFrame: true, seconds: 1.2) { delivered += 1; return true }
        #expect(delivered == 1)
        #expect(!state.shouldForceKeyFrame(at: 2, interval: 2))
        #expect(!state.shouldForceKeyFrame(at: 3.2, interval: 2))
        #expect(state.shouldForceKeyFrame(at: 3.7, interval: 2))
        #expect(!state.shouldForceKeyFrame(at: 3.8, interval: 2))
    }

    /// 2 個 callback 週期內只產生一次請求；確認成功後才允許下一個週期。
    @Test func oneRequestPerGopBoundary() {
        let state = VideoEncoderOutputState()
        #expect(state.shouldForceKeyFrame(at: 0, interval: 2))
        #expect(!state.shouldForceKeyFrame(at: 0.016, interval: 2))
        #expect(!state.shouldForceKeyFrame(at: 0.033, interval: 2))
        state.deliver(isKeyFrame: true, seconds: 0.02) { true }
        #expect(!state.shouldForceKeyFrame(at: 2.0, interval: 2))
        #expect(!state.shouldForceKeyFrame(at: 2.02, interval: 2))
        #expect(!state.shouldForceKeyFrame(at: 2.5, interval: 2))
        #expect(state.shouldForceKeyFrame(at: 2.52, interval: 2))
        #expect(!state.shouldForceKeyFrame(at: 2.536, interval: 2))
    }

    /// VT 內建 interval 是主要節奏；手動請求只在超過 interval + 寬限後作為 fallback。
    @Test func manualRequestIsFallbackAfterVTGrace() {
        let state = VideoEncoderOutputState()
        #expect(state.shouldForceKeyFrame(at: 0, interval: 2))
        state.deliver(isKeyFrame: true, seconds: 0.02) { true }
        // VT 在 2.0 秒自己交回 keyframe，手動請求不應在同一個邊界再打一顆。
        state.deliver(isKeyFrame: true, seconds: 2.0) { true }
        #expect(!state.shouldForceKeyFrame(at: 2.5, interval: 2))
        #expect(!state.shouldForceKeyFrame(at: 3.0, interval: 2))
        // 若 VT 到 4.5 秒仍沒有回呼，才由手動請求補上。
        #expect(state.shouldForceKeyFrame(at: 4.52, interval: 2))
    }

    /// yield 失敗（佇列滿）或之後 dropped() 都必須重新等 keyframe，
    /// 且等待期間 P 幀不得被放行。
    @Test func droppedKeyframeMustBeRetried() {
        let state = VideoEncoderOutputState()
        state.deliver(isKeyFrame: true, seconds: 1) { false }
        #expect(state.shouldForceKeyFrame(at: 1.01, interval: 2))
        state.deliver(isKeyFrame: true, seconds: 1.02) { true }
        state.dropped()
        var admitted = false
        state.deliver(isKeyFrame: false, seconds: 1.03) { admitted = true; return true }
        #expect(!admitted)
        #expect(state.shouldForceKeyFrame(at: 1.04, interval: 2))
    }

    /// 非同步 encode 失敗後，連 keyframe 都不放行；失敗碼在 owner 換 session
    /// 前持續存在（takeFailure 不清除）。
    @Test func asynchronousFailureBlocksEvenAKeyframe() {
        let state = VideoEncoderOutputState()
        #expect(state.recordFailure(-12911))
        #expect(!state.recordFailure(-12911))
        #expect(state.takeFailure() == -12911)
        var admitted = false
        state.deliver(isKeyFrame: true, seconds: 2) { admitted = true; return true }
        #expect(!admitted)
        #expect(state.takeFailure() == -12911)
    }

    /// 已 invalidate 的舊 state：deliver / recordFailure 全部無效，
    /// 新 state 從頭要求 keyframe。
    @Test func lateOldSessionCallbacksCannotConfirmNewSession() {
        let old = VideoEncoderOutputState()
        old.invalidate()
        let current = VideoEncoderOutputState()
        var delivered = 0
        old.deliver(isKeyFrame: true, seconds: 10) { delivered += 1; return true }
        #expect(!old.recordFailure(-1))
        #expect(delivered == 0)
        #expect(old.takeFailure() == nil)
        #expect(current.shouldForceKeyFrame(at: 10, interval: 2))
        current.deliver(isKeyFrame: true, seconds: 11) { delivered += 1; return true }
        #expect(delivered == 1)
    }

    /// interval == 0（停用週期 keyframe）時，開場仍必須先要一顆 keyframe；
    /// 成功後才不再週期性要求。
    @Test func startupStillRequiresSyncWhenPeriodicKeyframesDisabled() {
        let state = VideoEncoderOutputState()
        #expect(state.shouldForceKeyFrame(at: 1, interval: 0))
        state.deliver(isKeyFrame: true, seconds: 1) { true }
        #expect(!state.shouldForceKeyFrame(at: 100, interval: 0))
    }

    /// 100 個並行 callback 中夾一次 invalidate（模擬 VT callback 與 session
    /// 替換競態）：不得 crash，且 invalidate 後所有交付都被擋下。
    @Test func invalidationIsSafeAgainstConcurrentCallbacks() async {
        let state = VideoEncoderOutputState()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<100 {
                group.addTask {
                    state.deliver(isKeyFrame: true, seconds: Double(i)) { true }
                    if i == 50 { state.invalidate() }
                }
            }
        }
        var admitted = false
        state.deliver(isKeyFrame: true, seconds: 200) { admitted = true; return true }
        #expect(!admitted)
    }
    @Test func diagnosticsIgnoreStaleCallbacks() throws {
        let tracker = VideoPipelineEventTracker()
        let old = VideoEncoderOutputState(diagnostics: tracker)
        old.submitted()
        old.callback()
        old.deliver(isKeyFrame: false, seconds: 1) { true }
        old.deliver(isKeyFrame: true, seconds: 2) { true }
        old.invalidate()
        old.callback()
        old.recordFailure(-1)
        old.dropped()
        old.deliver(isKeyFrame: true, seconds: 3) { true }
        let snapshot = tracker.snapshot()
        #expect(snapshot.events["encoderCallback"]?.count == 1)
        #expect(snapshot.events["encoderDelivered"]?.count == 1)
        #expect(snapshot.events["encoderKeyFrameSuppressed"]?.count == 1)
        #expect(snapshot.events["encoderFailure"] == nil)
        #expect(snapshot.events["encoderDropped"] == nil)
        let decoded = try JSONDecoder().decode(VideoPipelineEventsSnapshot.self,
            from: JSONEncoder().encode(snapshot))
        #expect(decoded.id == snapshot.id)
        #expect(decoded.events["encoderKeyFrame"]?.count == 1)
    }

    @Test func ptsRegressionRequiresNewKeyFrame() {
        let state = VideoEncoderOutputState()
        #expect(state.shouldForceKeyFrame(at: 10, interval: 2))
        state.deliver(isKeyFrame: true, seconds: 10) { true }
        #expect(!state.shouldForceKeyFrame(at: 11, interval: 2))
        #expect(state.shouldForceKeyFrame(at: 1, interval: 2))
    }

    @Test func diagnosticFailureAndRejectedYieldAreDistinct() {
        let tracker = VideoPipelineEventTracker()
        let state = VideoEncoderOutputState(diagnostics: tracker)
        state.deliver(isKeyFrame: true, seconds: 1) { false }
        state.recordFailure(-123)
        let snapshot = tracker.snapshot()
        #expect(snapshot.events["encoderYieldRejected"]?.count == 1)
        #expect(snapshot.events["encoderDelivered"] == nil)
        #expect(snapshot.lastErrorCode == -123)
        #expect(snapshot.idle(for: .encoderDelivered) == nil)
    }
}
