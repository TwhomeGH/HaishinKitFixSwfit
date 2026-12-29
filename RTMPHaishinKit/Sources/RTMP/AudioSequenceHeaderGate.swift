/// Only a header accepted by the stream queue establishes the wire format.
/// A failed attempt leaves both the previous format and the wire clock intact.
struct AudioSequenceHeaderGate<Format: Equatable> {
    enum Result: Equatable {
        case unchanged
        case queued(first: Bool, retries: Int)
        case failed(build: Bool, attempts: Int)
    }

    private var committed: Format?
    private var failures = 0

    mutating func prepare<Header>(
        _ format: Format,
        build: (Bool) -> Header?,
        enqueue: (Header, Bool) -> Bool
    ) -> Result {
        guard format != committed else {
            failures = 0
            return .unchanged
        }
        let first = committed == nil
        guard let header = build(first) else {
            failures += 1
            return .failed(build: true, attempts: failures)
        }
        guard enqueue(header, first) else {
            failures += 1
            return .failed(build: false, attempts: failures)
        }
        committed = format
        defer { failures = 0 }
        return .queued(first: first, retries: failures)
    }
}
