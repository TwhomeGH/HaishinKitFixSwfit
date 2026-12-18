@testable import RTMPHaishinKit
import Testing

@Suite struct FirstMediaSendTests {
    @Test func splitFrameWaitsForLastByte() {
        var progress = FirstMediaSend()
        progress.enqueue(.video, completed: 100, queued: 350, wireBytes: 300)
        #expect(progress.popCompleted(150) == nil)
        #expect(progress.popCompleted(449) == nil)
        let frame = progress.popCompleted(450)
        #expect(frame?.kind == .video)
        #expect(frame?.wireBytes == 300)
        #expect(progress.popCompleted(600) == nil)
    }

    @Test func coalescedBatchCompletesBothInOrder() {
        var progress = FirstMediaSend()
        progress.enqueue(.audio, completed: 100, queued: 20, wireBytes: 20)
        progress.enqueue(.video, completed: 100, queued: 80, wireBytes: 60)
        let first = progress.popCompleted(200)
        let second = progress.popCompleted(200)
        #expect(first?.kind == .audio)
        #expect(second?.kind == .video)
        #expect(progress.popCompleted(200) == nil)
    }
}
