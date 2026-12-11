import AVFoundation
import CoreMedia
import Foundation

protocol RTMPTimeConvertible {
    var seconds: TimeInterval { get }
}

private let kRTMPTimestamp_defaultTimeInterval: TimeInterval = 0

/// 舊呼叫策略的 delta 上限（ms）；影片使用 preserveForwardGaps，不套用此截限。
private let kRTMPTimestamp_maxDelta: TimeInterval = 2000
private let kRTMPTimestamp_preferredDeltaDriftTolerance: TimeInterval = 80
private let kRTMPTimestamp_preferredDeltaMaxCorrection: TimeInterval = 5
private let kRTMPTimestamp_preferredDeltaCorrectionRatio: TimeInterval = 0.1

/// 單軌時間戳診斷；僅保存固定大小的統計，不持有媒體樣本。
/// generated 指已產生的 RTMP delta 累計，不代表入列、socket 完成或伺服器確認。
struct RTMPTimestampDiagnostics {
    private(set) var firstSourceSeconds: Double?
    private(set) var lastSourceSeconds: Double?
    private(set) var sourceRegressions = 0
    private(set) var sourceGaps = 0
    private(set) var sourceRebases = 0
    private(set) var clampCount = 0
    private(set) var correctionCount = 0
    private(set) var lastDiscontinuitySeconds: Double?
    private(set) var maxSourceGapSeconds: Double = 0
    private(set) var lastRetimingSeconds: Double = 0
    private(set) var lastEffectiveSeconds: Double = 0
    private(set) var lastSourceStepSeconds: Double = 0
    private(set) var lastGeneratedDeltaSeconds: Double = 0
    private(set) var generatedSeconds: Double = 0

    /// 記錄呼叫端原始時間與修正後時間；不參與時間戳決策。
    /// - Parameters:
    ///   source: 呼叫端未補償的來源秒數。
    ///   effective: 實際交給時間戳演算法的秒數。
    ///   delta: 本次產生的 RTMP delta（秒）。
    ///   generated: RTMP delta 累計秒數。
    ///   clamped: 是否以舊 delta 取代異常跳變。
    ///   corrected: 是否套用 preferredDelta 的漂移修正或跳轉。
    mutating func record(source: Double, effective: Double, delta: Double,
                         generated: Double, clamped: Bool, corrected: Bool,
                         rebased: Bool = false) {
        if let previous = lastSourceSeconds {
            let step = source - previous
            lastSourceStepSeconds = step
            maxSourceGapSeconds = max(maxSourceGapSeconds, step)
            if step < 0 {
                sourceRegressions += 1
                lastDiscontinuitySeconds = source
            }
            if step > 2 {
                sourceGaps += 1
                lastDiscontinuitySeconds = source
            }
        } else {
            firstSourceSeconds = source
        }
        lastSourceSeconds = source
        lastRetimingSeconds = effective - source
        lastEffectiveSeconds = effective
        lastGeneratedDeltaSeconds = delta
        generatedSeconds = generated
        if rebased { sourceRebases += 1 }
        if clamped { clampCount += 1 }
        if corrected { correctionCount += 1 }
    }

    /// 原始來源經過時間減去產生的 RTMP 時間；正值表示輸出時間較短。
    var sourceMinusGeneratedSeconds: Double? {
        guard let firstSourceSeconds, let lastSourceSeconds else { return nil }
        return lastSourceSeconds - firstSourceSeconds - generatedSeconds
    }

    /// 比較兩軌最近觀測的來源偏移與 wire 偏移；未配對內容，不是感知音畫同步量測。
    /// 正值表示 wire 的 video-minus-audio 比來源更大；不同時鐘域時不可解讀為校正量。
    func relativeOffsetError(comparedTo audio: RTMPTimestampDiagnostics) -> Double? {
        guard let videoSource = lastSourceSeconds, let audioSource = audio.lastSourceSeconds else { return nil }
        return (generatedSeconds - audio.generatedSeconds) - (videoSource - audioSource)
    }

    /// 供既有低頻診斷日誌使用；未收到樣本的欄位明確顯示 unknown。
    var logDescription: String {
        func number(_ value: Double?) -> String {
            value.map { String(format: "%.6f", $0) } ?? "unknown"
        }
        return "sourceStart=\(number(firstSourceSeconds)) sourceLast=\(number(lastSourceSeconds)) effective=\(number(lastSourceSeconds == nil ? nil : lastEffectiveSeconds)) generated=\(number(generatedSeconds)) sourceMinusGenerated=\(number(sourceMinusGeneratedSeconds)) retime=\(number(lastRetimingSeconds)) sourceStep=\(number(lastSourceStepSeconds)) generatedDelta=\(number(lastGeneratedDeltaSeconds)) regress=\(sourceRegressions) gapsOver2s=\(sourceGaps) maxGap=\(number(maxSourceGapSeconds)) rebases=\(sourceRebases) clamps=\(clampCount) corrections=\(correctionCount) lastDiscontinuity=\(number(lastDiscontinuitySeconds))"
    }
}

struct RTMPTimestamp<T: RTMPTimeConvertible> {
    private(set) var diagnostics = RTMPTimestampDiagnostics()
    private var startedAt = kRTMPTimestamp_defaultTimeInterval
    private(set) var updatedAt = kRTMPTimestamp_defaultTimeInterval
    /// 來源時間基準；與 wire `updatedAt` 分離，避免把來源跳變和輸出節奏混在一起。
    private var lastSourceSeconds: TimeInterval?
    /// 音訊來源倒退後的時鐘位移；累積誤差比較不得把舊時鐘域的差距補回。
    private var preferredSourceOffset: TimeInterval = 0
    private var timedeltaFraction: TimeInterval = kRTMPTimestamp_defaultTimeInterval
    private var lastRawTimestamp: UInt32 = 0
    private var rolloverCount: UInt64 = 0
    private var lastDelta: TimeInterval = 0
    // 上一次「正常」的 delta（ms），基準跳變時用它維持 wire 平滑。
    private var lastNormalDelta: TimeInterval = 0
    // Sum of every delta actually sent on the wire (seconds). Only ever moves
    // forward, so it stays valid across camera PTS base shifts ("invalid
    // sequence" resets) — that is what a sequence header must carry: the real
    // wire-cumulative position, not the camera-relative PTS and not 0.
    private(set) var cumulativeTime: TimeInterval = kRTMPTimestamp_defaultTimeInterval

    /// 產生 RTMP 毫秒差值。影片可保留真實向前間隔，避免缺幀期間被從時間軸刪除。
    /// - Parameters:
    ///   - value: 封裝使用的媒體時間，單位秒。
    ///   - source: 警告日誌的來源名稱。
    ///   - allowJump: 允許音訊節奏修正直接追上大幅向前漂移。
    ///   - preferredDelta: 壓縮音訊封包的標稱時長；nil 使用來源差值。
    ///   - originalSeconds: 補償前時間，僅供診斷。
    ///   - preserveForwardGaps: 保留有限且可表示的向前間隔；不把長間隔當作時鐘重設。
    ///   - maxForwardGapSeconds: 可選的保留上限；超過時壓縮成上一個正常 delta。
    ///     只給直播影片使用，避免單次長缺口讓播放器停在空洞後不回來。
    /// - Returns: 本次毫秒差值；無法表示的時間回傳零並保留原基準，另記錄警告。
    mutating func update(_ value: T, source: String = "", allowJump: Bool = false, preferredDelta: TimeInterval? = nil, originalSeconds: TimeInterval? = nil, preserveForwardGaps: Bool = false, maxForwardGapSeconds: TimeInterval? = nil) -> UInt32 {
        guard value.seconds.isFinite else {
            logger.warn("RTMPTimestamp invalid: \(source) non-finite source")
            return 0
        }
        if let preferredDelta, !preferredDelta.isFinite || preferredDelta <= 0 || preferredDelta * 1000 > Double(UInt32.max) - 1 {
            logger.warn("RTMPTimestamp invalid: \(source) invalid packet duration")
            return 0
        }
        let usesPreferredDelta = preferredDelta != nil
        // 零秒是合法來源 PTS，不能用它判斷是否尚未收到首筆。
        if lastSourceSeconds == nil {
            startedAt = value.seconds
            updatedAt = value.seconds
            lastSourceSeconds = value.seconds
            lastNormalDelta = 0
            diagnostics.record(source: originalSeconds ?? value.seconds, effective: value.seconds, delta: 0, generated: cumulativeTime, clamped: false, corrected: false)
            return 0
        }
        // 來源時間與 wire 時間分開；音訊的 preferredDelta 不可以拿 wire 當來源基準。
        let sourceReference = usesPreferredDelta ? (lastSourceSeconds ?? value.seconds) : updatedAt
        let sourceTimedelta = (value.seconds - sourceReference) * 1000
        if (preserveForwardGaps || usesPreferredDelta) && (!sourceTimedelta.isFinite || sourceTimedelta > Double(UInt32.max) - 1) {
            logger.warn("RTMPTimestamp invalid: \(source) delta outside RTMP range")
            return 0
        }
        var timedelta = sourceTimedelta
        var clamped = false
        var corrected = false
        var rebased = false
        // 基準跳變 clamp：RTMP type-1/type-2 的 timestamp 是「相對 delta 累積」
        // 而非絕對值，下游的絕對時間 = 所有 delta 的累積和。因此：
        //  - 倒退（delta < 0）：clamp 到 0（視為同刻），不重置基準
        //  - 向前大跳（delta > maxDelta，如 13000→15000 產生 2000 秒）：用
        //    上一次正常 delta 維持平滑，避免巨大 timestamp 跳變讓下游誤判為
        //    gap/seek → 畫面凍結、音訊中斷、AV 自動修正（斷流）
        // 影片指定 preserveForwardGaps，跳過向前截限以保留真實停頓；
        // 其他呼叫仍保留相容策略，診斷記錄來源與累計差距。
        // 音訊的 preferredDelta 只抑制小抖動；真正的來源缺口或倒退必須
        // 保留 A/V 時間關係，否則慢速修正會讓音畫逐漸分離。
        if let preferredDelta {
            let preferredTimedelta = preferredDelta * 1000
            let drift = sourceTimedelta - preferredTimedelta
            // 比較同一軌「來源經過時間」與「下一包預計 wire 時間」，包含尚未輸出的毫秒餘數。
            // 只看相鄰來源 delta 會漏掉每包都很小、但整場累積成秒的速差。
            let cumulativeDrift = (value.seconds - startedAt - preferredSourceOffset - cumulativeTime) * 1000
                - timedeltaFraction - preferredTimedelta
            if sourceTimedelta < -kRTMPTimestamp_preferredDeltaDriftTolerance {
                // 來源時鐘倒退：視為新的來源基準，wire 仍以正常封包節奏前進。
                rebased = true
                corrected = true
                timedelta = preferredTimedelta
                preferredSourceOffset = value.seconds - startedAt - cumulativeTime
                    - (timedeltaFraction + preferredTimedelta) / 1000
            } else if allowJump && kRTMPTimestamp_preferredDeltaDriftTolerance < drift {
                // 真正的向前缺口：保留來源 gap，避免把音訊時間軸壓縮掉。
                corrected = true
                timedelta = sourceTimedelta
            } else if kRTMPTimestamp_preferredDeltaDriftTolerance < abs(cumulativeDrift) {
                corrected = true
                let correction = max(
                    -kRTMPTimestamp_preferredDeltaMaxCorrection,
                    min(kRTMPTimestamp_preferredDeltaMaxCorrection, cumulativeDrift * kRTMPTimestamp_preferredDeltaCorrectionRatio)
                )
                timedelta = max(0, preferredTimedelta + correction)
            } else {
                timedelta = preferredTimedelta
            }
        }
        if timedelta < 0 {
            logger.warn("RTMPTimestamp jump: \(source) new=\(value.seconds) last=\(updatedAt) delta=\(timedelta)ms")
            clamped = true
            timedelta = lastNormalDelta
        } else if timedelta > kRTMPTimestamp_maxDelta, !allowJump, !preserveForwardGaps {
            logger.warn("RTMPTimestamp jump: \(source) new=\(value.seconds) last=\(updatedAt) delta=\(timedelta)ms")
            clamped = true
            timedelta = lastNormalDelta
        } else if let maxForwardGapSeconds,
                  maxForwardGapSeconds.isFinite,
                  maxForwardGapSeconds > 0,
                  timedelta > maxForwardGapSeconds * 1000 {
            // 直播影片的來源可能長時間沒有回呼；保留整段 gap 會讓下游看到
            // video-only 空洞。只在呼叫端明確給上限時壓縮，短 VFR gap 不受影響。
            logger.warn("RTMPTimestamp gap compressed: \(source) gap=\(timedelta)ms limit=\(maxForwardGapSeconds * 1000)ms")
            clamped = true
            timedelta = lastNormalDelta
        }
        timedeltaFraction += timedelta.truncatingRemainder(dividingBy: 1)
        if 1 <= timedeltaFraction {
            timedeltaFraction -= 1
            timedelta += 1
        }
        let wireTimedelta = TimeInterval(UInt32(timedelta))
        if usesPreferredDelta {
            updatedAt += wireTimedelta / 1000
        } else {
            updatedAt = value.seconds
        }
        lastSourceSeconds = value.seconds
        cumulativeTime += wireTimedelta / 1000
        lastNormalDelta = wireTimedelta
        diagnostics.record(source: originalSeconds ?? value.seconds, effective: value.seconds, delta: wireTimedelta / 1000, generated: cumulativeTime, clamped: clamped, corrected: corrected, rebased: rebased)
        return UInt32(wireTimedelta)
    }

    mutating func update(_ message: some RTMPMessage, chunkType: RTMPChunkType) {
        switch chunkType {
        case .zero:
            let rawTimestamp = message.timestamp
            if startedAt == 0 {
                startedAt = TimeInterval(rawTimestamp) / 1000
                updatedAt = TimeInterval(rawTimestamp) / 1000
                lastRawTimestamp = rawTimestamp
                lastDelta = 0
            } else {
                // Detect 32-bit unsigned rollover
                if rawTimestamp < lastRawTimestamp && (lastRawTimestamp - rawTimestamp) > 0x80000000 {
                    rolloverCount += 1
                } else if rawTimestamp > lastRawTimestamp && (rawTimestamp - lastRawTimestamp) > 0x80000000 {
                    // Prevent negative rollover if packets arrive slightly out of order near boundary
                    if rolloverCount > 0 {
                        rolloverCount -= 1
                    }
                }
                
                let continuousTimestamp = UInt64(rawTimestamp) + (rolloverCount << 32)
                let previousUpdatedAt = updatedAt
                updatedAt = TimeInterval(continuousTimestamp) / 1000
                
                // For Type 0, calculate the delta relative to the previous timestamp
                if updatedAt > previousUpdatedAt {
                    lastDelta = updatedAt - previousUpdatedAt
                } else {
                    lastDelta = 0
                }
                lastRawTimestamp = rawTimestamp
            }
        case .one, .two:
            lastDelta = TimeInterval(message.timestamp) / 1000
            updatedAt += lastDelta
        case .three:
            updatedAt += lastDelta
        }
    }

    mutating func clear() {
        diagnostics = RTMPTimestampDiagnostics()
        startedAt = kRTMPTimestamp_defaultTimeInterval
        updatedAt = kRTMPTimestamp_defaultTimeInterval
        lastSourceSeconds = nil
        preferredSourceOffset = 0
        timedeltaFraction = kRTMPTimestamp_defaultTimeInterval
        lastRawTimestamp = 0
        rolloverCount = 0
        lastDelta = 0
        lastNormalDelta = 0
        cumulativeTime = kRTMPTimestamp_defaultTimeInterval
    }
}

extension AVAudioTime: RTMPTimeConvertible {
    var seconds: TimeInterval {
        AVAudioTime.seconds(forHostTime: hostTime)
    }
}

extension RTMPTimestamp where T == AVAudioTime {
    var value: AVAudioTime {
        return AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: updatedAt))
    }
}

extension CMTime: RTMPTimeConvertible {
}

extension RTMPTimestamp where T == CMTime {
    var value: CMTime {
        return CMTime(seconds: updatedAt, preferredTimescale: 1000)
    }
}
