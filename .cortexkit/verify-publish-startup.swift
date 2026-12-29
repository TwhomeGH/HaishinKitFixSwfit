// Compile with the production AudioSequenceHeaderGate and VideoStartupAudit.
@main
struct VerifyPublishStartup {
    static func main() {
        var gate = AudioSequenceHeaderGate<Int>()
        var wire: [String] = []
        var builds = 0
        func send(_ rate: Int, valid: Bool = true, open: Bool = true) -> AudioSequenceHeaderGate<Int>.Result {
            let result = gate.prepare(rate) { first -> String? in
                builds += 1
                return valid ? "header:\(rate):\(first)" : nil
            } enqueue: { header, _ in
                guard open else { return false }
                wire.append(header)
                return true
            }
            if case .failed = result { return result }
            wire.append("raw:\(rate)")
            return result
        }

        precondition(send(48000, valid: false) == .failed(build: true, attempts: 1))
        precondition(send(48000, open: false) == .failed(build: false, attempts: 2))
        precondition(wire.isEmpty)
        precondition(send(48000) == .queued(first: true, retries: 2))
        precondition(send(48000) == .unchanged && builds == 3)
        precondition(wire == ["header:48000:true", "raw:48000", "raw:48000"])
        precondition(send(44100, valid: false) == .failed(build: true, attempts: 1))
        precondition(wire.count == 3)
        precondition(send(44100) == .queued(first: false, retries: 1))
        precondition(wire.suffix(2) == ["header:44100:false", "raw:44100"])
        gate = .init()
        precondition(send(44100) == .queued(first: true, retries: 0))

        var audit = VideoStartupAudit()
        precondition(audit.record(.input, pts: 1, start: 1.5)?.contains("ptsMinusStartMs=-500") == true)
        precondition(audit.record(.input, pts: 1.1, start: 1.5) == nil)
        precondition(audit.record(.filtered, pts: 1, start: 1.5, reason: "beforeStart")?.contains("reason=beforeStart") == true)
        precondition(audit.record(.filtered, pts: 1.2, start: 1.5) == nil)
        precondition(audit.record(.dropped, pts: 2, start: 1.5)?.contains("FirstVideoDropped") == true)
        precondition(audit.record(.accepted, pts: 3, start: 1.5)?.contains("FirstVideoAccepted") == true)
        precondition(audit.record(.accepted, pts: 4, start: 1.5) == nil)
        audit = .init()
        precondition(audit.record(.accepted, pts: 5, start: 5) != nil)
        precondition(audit.record(.filtered, pts: 6, start: 5) == nil)
        print("PASS: header ordering, failure/retry, format changes, republish, startup milestones")
    }
}
