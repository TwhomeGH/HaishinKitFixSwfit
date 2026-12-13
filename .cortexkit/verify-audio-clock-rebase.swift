import Foundation

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct AudioClockRebaseCheck {
    static func main() {
        check(AudioClockRebase.shouldMove(current: 0, incoming: 48_000), "initial forward")
        check(AudioClockRebase.resolvedSampleTime(current: 0, incoming: 48_000) == 48_000,
              "initial resolved")

        check(AudioClockRebase.shouldMove(current: 48_000, incoming: 49_024), "forward")
        check(AudioClockRebase.resolvedSampleTime(current: 48_000, incoming: 49_024) == 49_024,
              "forward resolved")

        check(!AudioClockRebase.shouldMove(current: 48_000, incoming: 17_313), "backward rejected")
        check(AudioClockRebase.resolvedSampleTime(current: 48_000, incoming: 17_313) == 48_000,
              "backward keeps current")

        check(!AudioClockRebase.shouldMove(current: 48_000, incoming: 48_000), "equal rejected")
        check(AudioClockRebase.resolvedSampleTime(current: 48_000, incoming: 48_000) == 48_000,
              "equal keeps current")

        print("AudioClockRebase checks passed")
    }
}
