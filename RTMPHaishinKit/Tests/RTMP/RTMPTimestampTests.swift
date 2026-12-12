import AVFoundation
import Foundation
@testable import RTMPHaishinKit
import Testing

@Suite struct RTMPTimestampTests {
    /// 零秒起點不得讓第二筆再次歸零；清除後也必須保留同樣行為。
    @Test func zeroOriginPreservesFirstIntervalAfterReset() {
        var timestamp = RTMPTimestamp<CMTime>()
        for _ in 0..<2 {
            _ = timestamp.update(.zero, preserveForwardGaps: true)
            let delta = timestamp.update(CMTime(value: 33, timescale: 1000), preserveForwardGaps: true)
            #expect(delta == 33)
            #expect(timestamp.diagnostics.firstSourceSeconds == 0)
            timestamp.clear()
        }
    }

    /// 明確揭露起始差被抹除的既有限制；交付先後不能改變診斷結果。
    @Test(arguments: [true, false]) func reportsLostStartupOffset(videoFirst: Bool) {
        var video = RTMPTimestamp<CMTime>()
        var audio = RTMPTimestamp<CMTime>()
        let v = CMTime(value: 100200, timescale: 1000)
        let a = CMTime(value: 100000, timescale: 1000)
        if videoFirst { _ = video.update(v) }
        _ = audio.update(a)
        if !videoFirst { _ = video.update(v) }
        let error = video.diagnostics.relativeOffsetError(comparedTo: audio.diagnostics)
        #expect(abs((error ?? 999) + 0.2) < 0.000001)
        video.clear()
        #expect(video.diagnostics.relativeOffsetError(comparedTo: audio.diagnostics) == nil)
    }

    /// 每包偏差小於門檻仍需追蹤累積誤差，正負速差均不得無限累積。
    @Test(arguments: [0.02134, 0.021326]) func boundsAccumulatedSubthresholdAudioDrift(step: Double) {
        var video = RTMPTimestamp<CMTime>()
        var audio = RTMPTimestamp<CMTime>()
        for i in 0...100000 {
            let time = CMTime(seconds: 100 + Double(i) * step, preferredTimescale: 1_000_000)
            _ = video.update(time, preserveForwardGaps: true)
            _ = audio.update(time, allowJump: true, preferredDelta: 1024.0 / 48000)
        }
        let error = video.diagnostics.relativeOffsetError(comparedTo: audio.diagnostics)
        #expect(abs(error ?? 999) < 0.082)
        #expect(audio.diagnostics.correctionCount > 0)
    }

    /// 時鐘倒退採用新來源基準後，後續正常封包不能被累積誤差持續拉慢。
    @Test func backwardRebaseDoesNotCreateCorrectionDebt() {
        var audio = RTMPTimestamp<CMTime>()
        let step = 1024.0 / 48000
        _ = audio.update(CMTime(seconds: 100, preferredTimescale: 1_000_000), preferredDelta: step)
        _ = audio.update(CMTime(seconds: 90, preferredTimescale: 1_000_000), preferredDelta: step)
        for i in 1...1000 {
            _ = audio.update(CMTime(seconds: 90 + Double(i) * step, preferredTimescale: 1_000_000), preferredDelta: step)
        }
        #expect(audio.diagnostics.sourceRebases == 1)
        #expect(audio.diagnostics.correctionCount == 1)
        #expect(abs(audio.cumulativeTime - 1001 * step) < 0.002)
    }

    @Test func invalidPacketDurationDoesNotAdvanceState() {
        var audio = RTMPTimestamp<CMTime>()
        for duration in [Double.nan, Double.infinity, -1, 0] {
            let result = audio.update(.zero, preferredDelta: duration)
            #expect(result == 0)
            #expect(audio.diagnostics.firstSourceSeconds == nil)
        }
    }

    /// 同一組來源樣本即使以不同跨軌順序交付，也不得依另一軌進度重標。
    @Test func deliveryOrderDoesNotChangePerTrackTimeline() {
        func run(_ videoFirst: Bool) -> (Double, Double) {
            var video = RTMPTimestamp<CMTime>()
            var audio = RTMPTimestamp<CMTime>()
            let videoTimes = [100.2, 100.233, 104.2, 104.233]
            let audioTimes = [100.0, 100.021333, 100.042666, 100.063999]
            for index in 0..<4 {
                if videoFirst {
                    _ = video.update(CMTime(seconds: videoTimes[index], preferredTimescale: 1_000_000), preserveForwardGaps: true)
                }
                _ = audio.update(CMTime(seconds: audioTimes[index], preferredTimescale: 1_000_000), allowJump: true, preferredDelta: 1024.0 / 48000)
                if !videoFirst {
                    _ = video.update(CMTime(seconds: videoTimes[index], preferredTimescale: 1_000_000), preserveForwardGaps: true)
                }
            }
            // 各軌仍獨立歸零，起始差是已知限制，不以回呼時間推測補回。
            #expect(abs((video.diagnostics.firstSourceSeconds ?? 0) - (audio.diagnostics.firstSourceSeconds ?? 0) - 0.2) < 0.001)
            #expect(video.diagnostics.lastRetimingSeconds == 0)
            #expect(audio.diagnostics.lastRetimingSeconds == 0)
            return (video.cumulativeTime, audio.cumulativeTime)
        }
        let first = run(true)
        let second = run(false)
        #expect(first.0 == second.0)
        #expect(first.1 == second.1)
        #expect(abs(first.0 - 4.033) < 0.002)
        #expect(abs(first.1 - 0.064) < 0.002)
    }

    /// log-59 的兩次長間隔不得累積成七秒的影片時間縮短。
    @Test func videoPreservesRepeatedForwardGaps() {
        var timestamp = RTMPTimestamp<CMTime>()
        let times = [100.0, 100.03, 103.613002, 103.646332, 107.146332, 107.162999]
        for seconds in times {
            _ = timestamp.update(CMTime(seconds: seconds, preferredTimescale: 1_000_000), preserveForwardGaps: true)
        }
        #expect(timestamp.diagnostics.sourceGaps == 2)
        #expect(timestamp.diagnostics.clampCount == 0)
        #expect(abs(timestamp.cumulativeTime - (times.last! - times[0])) < 0.002)
        #expect(abs(timestamp.diagnostics.sourceMinusGeneratedSeconds ?? 100) < 0.002)
    }

    /// 直播影片可設定上限：短 VFR gap 保留，超過上限的單次長缺口壓縮。
    @Test func videoForwardGapCapOnlyCompressesLongGap() {
        var short = RTMPTimestamp<CMTime>()
        _ = short.update(CMTime(seconds: 100, preferredTimescale: 1000), preserveForwardGaps: true, maxForwardGapSeconds: 2)
        _ = short.update(CMTime(seconds: 100.033, preferredTimescale: 1000), preserveForwardGaps: true, maxForwardGapSeconds: 2)
        let shortGap = short.update(CMTime(seconds: 102, preferredTimescale: 1000), preserveForwardGaps: true, maxForwardGapSeconds: 2)
        // CMTime 秒轉毫秒會有 1ms 截斷，保留 gap 的驗證使用容差。
        #expect(abs(Int(shortGap) - 1967) <= 1)
        #expect(short.diagnostics.clampCount == 0)

        var long = RTMPTimestamp<CMTime>()
        _ = long.update(CMTime(seconds: 100, preferredTimescale: 1000), preserveForwardGaps: true, maxForwardGapSeconds: 2)
        _ = long.update(CMTime(seconds: 100.033, preferredTimescale: 1000), preserveForwardGaps: true, maxForwardGapSeconds: 2)
        let longGap = long.update(CMTime(seconds: 103, preferredTimescale: 1000), preserveForwardGaps: true, maxForwardGapSeconds: 2)
        #expect(longGap == 33)
        #expect(long.diagnostics.clampCount == 1)
        #expect(abs(long.cumulativeTime - 0.066) < 0.001)
    }

    /// 長停頓可能使用 extended timestamp；不得以兩秒或 24-bit 邊界縮短。
    @Test func videoPreservesExtendedTimestampGap() {
        var timestamp = RTMPTimestamp<CMTime>()
        _ = timestamp.update(CMTime(seconds: 100, preferredTimescale: 1000), preserveForwardGaps: true)
        let gap = timestamp.update(CMTime(seconds: 18100, preferredTimescale: 1000), preserveForwardGaps: true)
        #expect(gap == 18_000_000)
        #expect(timestamp.cumulativeTime == 18000)
    }

    /// 無效或超出 UInt32 毫秒範圍時保留基準，下一筆有效影片仍能延續。
    @Test func invalidVideoTimeDoesNotReplaceBaseline() {
        var timestamp = RTMPTimestamp<CMTime>()
        _ = timestamp.update(CMTime(seconds: 100, preferredTimescale: 1000), preserveForwardGaps: true)
        let invalid = timestamp.update(.invalid, preserveForwardGaps: true)
        let excessive = timestamp.update(CMTime(seconds: 5_000_100, preferredTimescale: 1000), preserveForwardGaps: true)
        #expect(invalid == 0)
        #expect(excessive == 0)
        #expect(timestamp.updatedAt == 100)
        let resumed = timestamp.update(CMTime(seconds: 103, preferredTimescale: 1000), preserveForwardGaps: true)
        #expect(resumed == 3000)
    }

    /// 保留舊呼叫策略的診斷覆蓋；正式影片路徑已明確啟用 preserveForwardGaps。
    @Test func videoGapExposesShortenedTimeline() {
        var timestamp = RTMPTimestamp<CMTime>()
        for seconds in [100.0, 100.03, 103.496433, 103.526433] {
            _ = timestamp.update(CMTime(seconds: seconds, preferredTimescale: 1_000_000))
        }
        let diagnostics = timestamp.diagnostics
        #expect(diagnostics.clampCount == 1)
        #expect(diagnostics.sourceGaps == 1)
        #expect(abs(diagnostics.maxSourceGapSeconds - 3.466433) < 0.001)
        #expect((diagnostics.sourceMinusGeneratedSeconds ?? 0) > 3.4)
    }

    @Test func updateCMTime() throws {
        let times: [CMTime] = [
            CMTime(value: 286340171565869, timescale: 1000000000),
            CMTime(value: 286340204889958, timescale: 1000000000),
            CMTime(value: 286340238223357, timescale: 1000000000),
            CMTime(value: 286340271560111, timescale: 1000000000),
            CMTime(value: 286340304906325, timescale: 1000000000),
            CMTime(value: 286340338232723, timescale: 1000000000),
            CMTime(value: 286340338232723, timescale: 1000000000)
        ]
        var timestamp = RTMPTimestamp<CMTime>()
        #expect(timestamp.update(times[0]) == 0)
        #expect(timestamp.update(times[1]) == 33)
        #expect(timestamp.update(times[2]) == 33)
        #expect(timestamp.update(times[3]) == 33)
        #expect(timestamp.update(times[4]) == 34)
        #expect(timestamp.update(times[5]) == 33)
    }

    @Test func updateAVAudioTime() throws {
        let times: [AVAudioTime] = [
            .init(hostTime: 6901294874500, sampleTime: 13802589749, atRate: 48000),
            .init(hostTime: 6901295386500, sampleTime: 13802590773, atRate: 48000),
            .init(hostTime: 6901295898500, sampleTime: 13802591797, atRate: 48000),
            .init(hostTime: 6901296410500, sampleTime: 13802592821, atRate: 48000),
            .init(hostTime: 6901296922500, sampleTime: 13802593845, atRate: 48000),
            .init(hostTime: 6901297434500, sampleTime: 13802594869, atRate: 48000)
        ]
        var timestamp = RTMPTimestamp<AVAudioTime>()
        #expect(timestamp.update(times[0]) == 0)
        #expect(timestamp.update(times[1]) == 21)
        #expect(timestamp.update(times[2]) == 21)
        #expect(timestamp.update(times[3]) == 22)
        #expect(timestamp.update(times[4]) == 21)
        #expect(timestamp.update(times[5]) == 21)
    }

    @Test func updateAVAudioTimeWithPreferredDelta() throws {
        let times: [AVAudioTime] = [
            .init(hostTime: AVAudioTime.hostTime(forSeconds: 100.000)),
            .init(hostTime: AVAudioTime.hostTime(forSeconds: 100.020)),
            .init(hostTime: AVAudioTime.hostTime(forSeconds: 100.057)),
            .init(hostTime: AVAudioTime.hostTime(forSeconds: 100.077)),
            .init(hostTime: AVAudioTime.hostTime(forSeconds: 100.114)),
            .init(hostTime: AVAudioTime.hostTime(forSeconds: 100.134))
        ]
        let aacPacketDuration = 1024.0 / 44100.0
        var timestamp = RTMPTimestamp<AVAudioTime>()
        #expect(timestamp.update(times[0], preferredDelta: aacPacketDuration) == 0)
        #expect(timestamp.update(times[1], preferredDelta: aacPacketDuration) == 23)
        #expect(timestamp.update(times[2], preferredDelta: aacPacketDuration) == 23)
        #expect(timestamp.update(times[3], preferredDelta: aacPacketDuration) == 23)
        #expect(timestamp.update(times[4], preferredDelta: aacPacketDuration) == 23)
        #expect(timestamp.update(times[5], preferredDelta: aacPacketDuration) == 24)
        #expect(abs(timestamp.updatedAt - (100.0 + aacPacketDuration * 5)) < 0.001)
    }

    @Test func updateAVAudioTimeWithPreferredDeltaCorrectsLargeSourceDrift() throws {
        let packetDuration = 0.023
        var timestamp = RTMPTimestamp<AVAudioTime>()
        #expect(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: 100.000)), preferredDelta: packetDuration) == 0)
        #expect(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: 100.023)), preferredDelta: packetDuration) == 23)
        #expect(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: 100.223)), preferredDelta: packetDuration) == 28)
        #expect(abs(timestamp.updatedAt - 100.051) < 0.001)
    }

    @Test func updateAVAudioTimeWithPreferredDeltaRebasesLargeNegativeSourceDrift() throws {
        let packetDuration = 0.023
        var timestamp = RTMPTimestamp<AVAudioTime>()
        #expect(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: 100.000)), preferredDelta: packetDuration) == 0)
        #expect(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: 100.023)), preferredDelta: packetDuration) == 23)
        // -100ms 來源倒退：重新建立來源基準，wire 保持正常封包節奏（不是 -5ms 慢速修正）。
        #expect(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: 99.923)), preferredDelta: packetDuration) == 23)
        #expect(abs(timestamp.updatedAt - 100.046) < 0.001)
        #expect(timestamp.diagnostics.sourceRebases == 1)
        // 下一筆以新基準正常前進，不再持續套用負向修正。
        #expect(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: 99.946)), preferredDelta: packetDuration) == 23)
        #expect(abs(timestamp.updatedAt - 100.069) < 0.001)
    }

    @Test func updateAVAudioTimeAllowJumpPreservesForwardGap() throws {
        let packetDuration = 0.023
        var timestamp = RTMPTimestamp<AVAudioTime>()
        #expect(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: 100.000)), preferredDelta: packetDuration) == 0)
        #expect(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: 100.023)), preferredDelta: packetDuration) == 23)
        // 127ms 真實來源缺口：保留 gap，避免被 preferredDelta 壓縮造成音畫偏移。
        // AVAudioTime 轉秒有浮點誤差，wire 又以整數毫秒截斷，允許 1ms 誤差。
        let gap = timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: 100.150)), allowJump: true, preferredDelta: packetDuration)
        #expect(abs(Double(gap) - 127) <= 1)
        #expect(abs(timestamp.updatedAt - 100.150) < 0.002)
        #expect(timestamp.diagnostics.sourceRebases == 0)
    }

    @Test func updateAVAudioTimePreferredDeltaKeeps48kAACCadence() throws {
        // AAC 1024 mono @48k → 21.333ms/pkt。來源以真實封包節奏前進時，preferredDelta
        // 路徑（updatedAt 以整數 wire 累加、非 snap 到來源）必須維持 21/21/22。
        //
        // 注意：不可用「持續偏離」的來源（例如 20/20/37、均值 ~26ms）期待全程 21/22——
        // 真碼對持續 drift 有刻意的慢速修正（tolerance 80ms、每包最多 +5ms），累積約
        // 20 包後就會往來源靠。jitter 抑制由 44100 的
        // updateAVAudioTimeWithPreferredDelta 覆蓋；本測試聚焦 48k cadence 本身。
        let packetDuration = 1024.0 / 48000.0
        var timestamp = RTMPTimestamp<AVAudioTime>()
        var wires: [UInt32] = []
        var source = 100.0
        for index in 0..<12 {
            if index > 0 { source += packetDuration }
            wires.append(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: source)), preferredDelta: packetDuration))
        }
        let deltas = Array(wires.dropFirst())
        #expect(deltas.allSatisfy { $0 == 21 || $0 == 22 }, "wire deltas must be 21/22 only, got \(deltas)")
        let mean = Double(deltas.reduce(0) { $0 + Int($1) }) / Double(deltas.count)
        #expect(abs(mean - 21.3333) < 0.2, "mean wire delta ~21.33ms, got \(mean)")
    }

    @Test func updateAVAudioTimeWithoutPreferredDeltaFollowsSourceCadence() throws {
        // packetDuration nil（如 sampleRate <= 0）時，wire 直接跟隨來源
        // 20/20/37ms 節奏——這是診斷用的來源簽名，與 preferredDelta 路徑成對。
        var timestamp = RTMPTimestamp<AVAudioTime>()
        var wires: [UInt32] = []
        var source = 100.0
        for index in 0..<7 {
            if index > 0 { source += [0.020, 0.020, 0.037][(index - 1) % 3] }
            wires.append(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: source))))
        }
        #expect(wires == [0, 20, 20, 37, 20, 20, 37])
    }

    @Test func updateAVAudioTimePreferredDeltaAllowJumpUsesSourceOnLargeDrift() throws {
        // allowJump（音訊 A/V resync 用）+ 來源大幅前跳 > jump threshold(500ms)：
        // 直接採用來源 delta 一次跳進同步範圍，而非被 drift 修正慢慢追。
        let packetDuration = 0.023
        var timestamp = RTMPTimestamp<AVAudioTime>()
        #expect(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: 100.000)), preferredDelta: packetDuration) == 0)
        // +600ms 前跳，drift 577ms > 500ms → jump 至來源 delta 600ms。
        #expect(timestamp.update(.init(hostTime: AVAudioTime.hostTime(forSeconds: 100.600)), allowJump: true, preferredDelta: packetDuration) == 600)
        #expect(abs(timestamp.updatedAt - 100.600) < 0.001)
    }
    /// 真實長間隔被縮短時，診斷仍保留來源與產生時間的差距。
    @Test func diagnosticsExposeClampedGapAndClear() {
        var timestamp = RTMPTimestamp<CMTime>()
        _ = timestamp.update(CMTime(seconds: 100, preferredTimescale: 1000))
        let normal = timestamp.update(CMTime(seconds: 100.04, preferredTimescale: 1000))
        let gap = timestamp.update(CMTime(seconds: 108.04, preferredTimescale: 1000))
        #expect(gap == normal)
        #expect(timestamp.diagnostics.sourceGaps == 1)
        #expect(timestamp.diagnostics.clampCount == 1)
        #expect((timestamp.diagnostics.sourceMinusGeneratedSeconds ?? 0) > 7.9)
        timestamp.clear()
        #expect(timestamp.diagnostics.firstSourceSeconds == nil)
        #expect(timestamp.diagnostics.clampCount == 0)
    }

    /// 重標時間與來源時間分開保存，不把補償後的時間冒充來源。
    @Test func diagnosticsPreserveOriginalBeforeRetiming() {
        var timestamp = RTMPTimestamp<CMTime>()
        _ = timestamp.update(CMTime(seconds: 100, preferredTimescale: 1000), originalSeconds: 99)
        _ = timestamp.update(CMTime(seconds: 100.04, preferredTimescale: 1000), originalSeconds: 98)
        #expect(timestamp.diagnostics.sourceRegressions == 1)
        #expect(timestamp.diagnostics.lastSourceSeconds == 98)
        #expect(abs(timestamp.diagnostics.lastRetimingSeconds - 2.04) < 0.001)
    }

    /// 診斷用的原始時間參數不得影響既有 preferredDelta 決策。
    @Test func diagnosticsDoNotChangeGeneratedDeltas() {
        var baseline = RTMPTimestamp<CMTime>()
        var observed = RTMPTimestamp<CMTime>()
        for seconds in [100.0, 100.023, 100.223, 100.823, 100.7] {
            let time = CMTime(seconds: seconds, preferredTimescale: 1000)
            let expected = baseline.update(time, allowJump: true, preferredDelta: 0.023)
            let actual = observed.update(time, allowJump: true, preferredDelta: 0.023, originalSeconds: seconds - 1)
            #expect(actual == expected)
        }
        #expect(observed.diagnostics.correctionCount > 0)
    }
}
