import Foundation
import Testing

@testable import HaishinKit

@Suite("AudioClockRebase：播放頭不可倒退")
struct AudioClockRebaseTests {
    @Test("初始化時允許前進")
    func movesOnInitialization() {
        #expect(AudioClockRebase.shouldMove(current: 0, incoming: 48_000))
        #expect(AudioClockRebase.resolvedSampleTime(current: 0, incoming: 48_000) == 48_000)
    }

    @Test("新位置在前方時允許前進")
    func movesForward() {
        #expect(AudioClockRebase.shouldMove(current: 48_000, incoming: 49_024))
        #expect(AudioClockRebase.resolvedSampleTime(current: 48_000, incoming: 49_024) == 49_024)
    }

    @Test("新位置在後方時保留目前播放頭")
    func rejectsRewind() {
        #expect(!AudioClockRebase.shouldMove(current: 48_000, incoming: 17_313))
        #expect(AudioClockRebase.resolvedSampleTime(current: 48_000, incoming: 17_313) == 48_000)
    }

    @Test("相同位置不重設")
    func keepsEqualPosition() {
        #expect(!AudioClockRebase.shouldMove(current: 48_000, incoming: 48_000))
        #expect(AudioClockRebase.resolvedSampleTime(current: 48_000, incoming: 48_000) == 48_000)
    }
}
