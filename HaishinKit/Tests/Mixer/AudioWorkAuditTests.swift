import Foundation
import Testing
@testable import HaishinKit

@Suite("音訊工作診斷：獨立觀測與限頻")
struct AudioWorkAuditTests {
    @Test("工作未返回仍可觀察處理時間，首次異常不等週期")
    func stalledWorkRemainsObservable() {
        let audit = AudioWorkAudit()
        let ticket = audit.enqueue(duration: 0.02, now: 0)
        audit.begin(ticket, now: 0)
        #expect(audit.report(now: 0) != nil)
        #expect(audit.report(now: 0.5) == nil)
        #expect(audit.report(now: 2)?.contains("runningSeconds=2.0") == true)
        #expect(audit.report(now: 3) == nil)
        audit.finish(now: 4)
        #expect(audit.report(now: 32)?.contains("maxProcess=4.0") == true)
    }

    @Test("等待時間追蹤有上限，總工作數不因追蹤缺口遺失")
    func boundedTracking() {
        let audit = AudioWorkAudit()
        for _ in 0..<600 { _ = audit.enqueue(duration: 0.01, now: 0) }
        let report = audit.report(now: 1) ?? ""
        #expect(report.contains("pending=600"))
        #expect(report.contains("trackedPending=512"))
        #expect(report.contains("trackingMisses=88"))
    }

    @Test("設定要求與套用世代分離，渲染失敗及未知時長明示")
    func settingsAndRenderFailure() {
        let audit = AudioWorkAudit()
        let generation = audit.requestSettings("aec=false")
        _ = audit.enqueue(duration: .nan, now: 0)
        audit.rendered(failed: true, progressed: false, error: "render -1")
        let before = audit.report(now: 0) ?? ""
        #expect(before.contains("settingsApplied=0"))
        #expect(before.contains("unknownDuration=1"))
        #expect(before.contains("renderErrors=1 noProgress=1"))
        audit.appliedSettings("aec=false", generation: generation)
        #expect(audit.report(now: 30)?.contains("settingsApplied=1") == true)
    }
}
