import Foundation
import Network
import Testing

@testable import RTMPHaishinKit

@Suite struct RTMPConnectionTests {
    private actor Script {
        var calls = 0
        var events: [String] = []

        func next(failures: Int) throws -> RTMPResponse {
            calls += 1
            if calls <= failures { throw RTMPSocket.Error.connectionTimedOut }
            return RTMPResponse(status: nil)
        }

        func record(_ event: RTMPConnection.ReconnectState) {
            switch event {
            case .started(let n, _): events.append("start\(n)")
            case .failed: events.append("failed")
            case .succeeded: events.append("unexpected success")
            case .exhausted: events.append("unexpected exhaustion")
            }
        }
    }

    @Test func initialRetryReturnsToCallerWithoutBackgroundSuccess() async throws {
        let connection = RTMPConnection(isReconnectEnabled: true, maxReconnectAttempts: 2, reconnectBaseDelay: 0)
        let script = Script()
        await connection.setOnReconnectStateChanged { await script.record($0) }
        _ = try await connection.connectUntilReady { _ in try await script.next(failures: 1) }
        #expect(await script.calls == 2)
        #expect(await script.events == ["start1"])
    }

    @Test func initialRetryPreservesLastErrorAndBudget() async throws {
        let connection = RTMPConnection(isReconnectEnabled: true, maxReconnectAttempts: 2, reconnectBaseDelay: 0)
        let script = Script()
        await connection.setOnReconnectStateChanged { await script.record($0) }
        do {
            _ = try await connection.connectUntilReady { _ in try await script.next(failures: 3) }
            Issue.record("Expected timeout")
        } catch RTMPSocket.Error.connectionTimedOut {}
        #expect(await script.calls == 3)
        #expect(await script.events == ["start1", "failed", "start2", "failed"])
    }

    @Test func retryDisabledMakesOneAttempt() async throws {
        let connection = RTMPConnection()
        let script = Script()
        do {
            _ = try await connection.connectUntilReady { _ in try await script.next(failures: 1) }
            Issue.record("Expected timeout")
        } catch RTMPSocket.Error.connectionTimedOut {}
        #expect(await script.calls == 1)
    }

    @Test func cancelledDelayDoesNotReconnect() async throws {
        let connection = RTMPConnection(isReconnectEnabled: true, reconnectBaseDelay: 30)
        let script = Script()
        let (events, signal) = AsyncStream.makeStream(of: Void.self)
        await connection.setOnReconnectStateChanged { _ in signal.yield(()) }
        let task = Task {
            try await connection.connectUntilReady { _ in try await script.next(failures: 1) }
        }
        for await _ in events { break }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch is CancellationError {}
        #expect(await script.calls == 1)
    }

    @Test func classifyInitialConnectionFailures() {
        #expect(RTMPConnection.canRetryConnect(RTMPConnection.Error.requestTimedOut))
        #expect(RTMPConnection.canRetryConnect(RTMPSocket.Error.connectionNotEstablished(.posix(.ECONNRESET))))
        #expect(!RTMPConnection.canRetryConnect(RTMPConnection.Error.requestFailed(response: .init(status: nil))))
        #expect(!RTMPConnection.canRetryConnect(RTMPConnection.Error.unsupportedCommand("invalid")))
        #expect(!RTMPConnection.canRetryConnect(CancellationError()))
    }

    @Test func releaseWhenConnectFails() async throws {
        weak var weakConnection: RTMPConnection?

        func connectToUnavailableLocalEndpoint() async {
            let connection = RTMPConnection()
            weakConnection = connection
            do {
                _ = try await connection.connect("rtmp://localhost:19350/live")
                Issue.record("Expected localhost:19350 to be unavailable during unit tests.")
            } catch {
                try? await connection.close()
            }
        }

        await connectToUnavailableLocalEndpoint()
        #expect(weakConnection == nil)
    }
}
