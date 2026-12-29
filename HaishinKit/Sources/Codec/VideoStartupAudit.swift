/// One observation per milestone per codec run. No sample buffers are retained.
struct VideoStartupAudit {
    enum Event: String {
        case input = "FirstVideoInput"
        case filtered = "FirstVideoFiltered"
        case dropped = "FirstVideoDropped"
        case accepted = "FirstVideoAccepted"
    }

    private var seen: Set<Event> = []

    mutating func record(_ event: Event, pts: @autoclosure () -> Double,
                         start: @autoclosure () -> Double, reason: String? = nil) -> String? {
        guard !seen.contains(.accepted), seen.insert(event).inserted else { return nil }
        let seconds = pts()
        let delta = (seconds - start()) * 1000
        return "event=\(event.rawValue) pts=\(seconds) ptsMinusStartMs=\(delta)" +
            (reason.map { " reason=\($0)" } ?? "")
    }
}
