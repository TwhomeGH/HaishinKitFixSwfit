import Foundation
import Testing
import VideoToolbox

@testable import HaishinKit

@Suite("VideoCodecSettings：關鍵幀間隔") struct VideoCodecSettingsTests {
    @Test("未知幀率：退回 duration") func keyFrameIntervalOptions_unknownFrameRate() {
        // 無 frameInterval / expectedFrameRate / measuredFrameRate → 不再用 30fps
        // 猜測幀數約束，退回純 duration（VFR 正確機制）。
        let settings = VideoCodecSettings(maxKeyFrameIntervalDuration: 2)
        let options = settings.makeKeyFrameIntervalOptions()

        #expect(options.number(for: .maxKeyFrameIntervalDuration)?.int32Value == 2)
        #expect(options.value(for: .maxKeyFrameInterval) == nil)
    }

    @Test("實測幀率：幀數約束") func keyFrameIntervalOptions_measuredFrameRate() {
        // sample buffer 實測幀率作為幀數約束基準。
        let settings = VideoCodecSettings(maxKeyFrameIntervalDuration: 2)
        let options = settings.makeKeyFrameIntervalOptions(measuredFrameRate: 45)

        #expect(options.number(for: .maxKeyFrameIntervalDuration)?.int32Value == 2)
        #expect(options.number(for: .maxKeyFrameInterval)?.int32Value == 90)
    }

    @Test("預期幀率：只作 hint，不換算固定幀數約束")
    func keyFrameIntervalOptions_expectedFrameRateDoesNotFixFrameCount() {
        let settings = VideoCodecSettings(maxKeyFrameIntervalDuration: 2, expectedFrameRate: 23)
        let options = settings.makeKeyFrameIntervalOptions()

        #expect(options.number(for: .maxKeyFrameIntervalDuration)?.int32Value == 2)
        #expect(options.value(for: .maxKeyFrameInterval) == nil)
    }

    @Test("frameInterval：幀數約束") func keyFrameIntervalOptions_frameInterval() {
        var settings = VideoCodecSettings(maxKeyFrameIntervalDuration: 2)
        settings.frameInterval = VideoCodecSettings.frameInterval10
        let options = settings.makeKeyFrameIntervalOptions()

        #expect(options.number(for: .maxKeyFrameIntervalDuration)?.int32Value == 2)
        #expect(options.number(for: .maxKeyFrameInterval)?.int32Value == 21)
    }

    @Test("高預期幀率：VFR 下不產生固定 120 frames")
    func keyFrameIntervalOptions_highExpectedFrameRateDoesNotCreateVFRGOP() {
        let settings = VideoCodecSettings(maxKeyFrameIntervalDuration: 2, expectedFrameRate: 60)
        let options = settings.makeKeyFrameIntervalOptions()

        #expect(options.number(for: .maxKeyFrameIntervalDuration)?.int32Value == 2)
        #expect(options.value(for: .maxKeyFrameInterval) == nil)
    }

    @Test("duration 為 0：automatic，不送 keyframe options")
    func keyFrameIntervalOptions_zeroDurationIsAutomatic() {
        let settings = VideoCodecSettings(maxKeyFrameIntervalDuration: 0)
        let options = settings.makeKeyFrameIntervalOptions()

        #expect(options.value(for: .maxKeyFrameIntervalDuration) == nil)
        #expect(options.value(for: .maxKeyFrameInterval) == nil)
    }

    @Test("duration 為 0：即使有幀率也不送幀數約束")
    func keyFrameIntervalOptions_zeroDurationIgnoresMeasuredFrameRate() {
        let settings = VideoCodecSettings(maxKeyFrameIntervalDuration: 0)
        let options = settings.makeKeyFrameIntervalOptions(measuredFrameRate: 45)

        #expect(options.value(for: .maxKeyFrameIntervalDuration) == nil)
        #expect(options.value(for: .maxKeyFrameInterval) == nil)
    }

    @Test("實測幀率作為 expectedFrameRate") func makeOptions_measuredFrameRateAsExpectedFrameRateHint() {
        // 來源幀率未知時，用測量值當 VT expectedFrameRate hint（官方：bitrate 須與 frame rate 一致）。
        let settings = VideoCodecSettings(maxKeyFrameIntervalDuration: 2)
        let options = settings.makeOptions(measuredFrameRate: 45)

        #expect(options.value(for: .expectedFrameRate) as? Double == 45)
    }
}

private extension Set where Element == VTSessionOption {
    func number(for key: VTSessionOptionKey) -> NSNumber? {
        value(for: key) as? NSNumber
    }

    func value(for key: VTSessionOptionKey) -> AnyObject? {
        first { $0.key == key }?.value
    }
}
