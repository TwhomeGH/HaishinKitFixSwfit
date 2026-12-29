import HaishinKit
import Testing

@testable import RTMPHaishinKit

@Suite struct RTMPStreamPublishTests {
    // 只替代 createStream RPC。Publish 經過真正的命令佇列、onStatus 和回應計時器。
    private func start(_ stream: RTMPStream, id: Double = 1) async throws -> Task<RTMPResponse, any Error> {
        let task = Task {
            try await stream.publishAttempt("test", type: .record) { _ in
                RTMPResponse(status: nil, arguments: [id])
            }
        }
        for _ in 0..<500 {
            if await stream.readyState == .publish { return task }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        task.cancel()
        throw RTMPStream.Error.invalidState
    }

    private func status(_ stream: RTMPStream, id: UInt32 = 1, success: Bool) async {
        let data: AMFObject = [
            "level": success ? "status" : "error",
            "code": success ? "NetStream.Publish.Start" : "NetStream.Publish.BadName",
            "description": "fixture"
        ]
        await stream.dispatch(RTMPCommandMessage(streamId: id, transactionId: 0, objectEncoding: .amf0,
            commandName: "onStatus", commandObject: nil, arguments: [data]), type: .zero)
    }

    private func checkIdle(_ stream: RTMPStream, resumable: Bool = false) async {
        #expect(await stream.readyState == .idle)
        #expect(await stream.id == RTMPStream.defaultID)
        #expect(await stream.info.resourceName == nil)
        #expect(!stream.outgoing.isRunning)
        #expect(await stream.hasPublishResources == false)
        #expect(await stream.hasResumeTarget == resumable)
    }

    @Test func rejectedThenRetryIgnoresOldStatus() async throws {
        let connection = RTMPConnection()
        defer { withExtendedLifetime(connection) {} }
        let stream = RTMPStream(connection: connection)
        let first = try await start(stream)
        #expect(!stream.outgoing.isRunning)
        await status(stream, success: false)
        do { _ = try await first.value; Issue.record("拒絕不可成功") }
        catch RTMPStream.Error.requestFailed { }
        await checkIdle(stream)
        try await stream.resumePublishing()
        let retry = try await start(stream, id: 2)
        await status(stream, success: true)
        await status(stream, id: 2, success: false)
        do { _ = try await retry.value; Issue.record("不可接受舊 stream 的回覆") }
        catch RTMPStream.Error.requestFailed { }
        await checkIdle(stream)
    }

    @Test func cancelDuringCreateReleasesConsumerBeforeRPCCompletes() async throws {
        let connection = RTMPConnection()
        defer { withExtendedLifetime(connection) {} }
        let stream = RTMPStream(connection: connection)
        let (responses, pending) = AsyncStream<CheckedContinuation<RTMPResponse, Never>>.makeStream()
        let task = Task {
            defer { pending.finish() }
            return try await stream.publishAttempt("test", type: .live) { _ in
                await withCheckedContinuation { reply in
                    pending.yield(reply)
                }
            }
        }
        var replies = responses.makeAsyncIterator()
        let reply = await replies.next()
        let suspended = try #require(reply)
        task.cancel()
        for _ in 0..<500 {
            if await stream.hasPublishResources == false { break }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        await checkIdle(stream)
        suspended.resume(returning: RTMPResponse(status: nil, arguments: [77.0]))
        do { _ = try await task.value; Issue.record("取消後不可發布") }
        catch is CancellationError { }
        await checkIdle(stream)
    }

    @Test func closeDuringCreateDiscardsLateStreamID() async throws {
        let connection = RTMPConnection()
        defer { withExtendedLifetime(connection) {} }
        let stream = RTMPStream(connection: connection)
        do {
            _ = try await stream.publishAttempt("test", type: .live) { _ in
                _ = try await stream.close()
                return RTMPResponse(status: nil, arguments: [77.0])
            }
            Issue.record("停止後不可沿用遲到的 ID")
        } catch is CancellationError { }
        await checkIdle(stream)
    }

    @Test func onlyCurrentGenerationCanRebuildCodecs() async throws {
        let connection = RTMPConnection()
        defer { withExtendedLifetime(connection) {} }
        let stream = RTMPStream(connection: connection)
        let first = try await start(stream)
        await status(stream, success: true)
        _ = try await first.value
        let original = await stream.publishGeneration
        let rebuilt = await stream.rebuildPipeline(ifCurrent: original)
        #expect(rebuilt)
        let current = await stream.publishGeneration
        #expect(current != original)
        #expect(stream.outgoing.isRunning)
        let duplicate = await stream.rebuildPipeline(ifCurrent: original)
        #expect(!duplicate)
        await stream.dispatch(.reset)
        let afterReset = await stream.rebuildPipeline(ifCurrent: current)
        #expect(!afterReset)
        #expect(!stream.outgoing.isRunning)
        let next = try await start(stream, id: 2)
        await status(stream, id: 2, success: true)
        _ = try await next.value
        let resumed = await stream.publishGeneration
        let stale = await stream.rebuildPipeline(ifCurrent: current)
        #expect(!stale)
        #expect(await stream.publishGeneration == resumed)
        #expect(stream.outgoing.isRunning)
        await stream.dispatch(.reset)
    }

    @Test func createFailureReleasesConsumer() async throws {
        let connection = RTMPConnection()
        defer { withExtendedLifetime(connection) {} }
        let stream = RTMPStream(connection: connection)
        do {
            _ = try await stream.publishAttempt("test", type: .live) { _ in
                throw RTMPConnection.Error.requestFailed(response: RTMPResponse(status: nil))
            }
            Issue.record("createStream 拒絕不可成功")
        } catch RTMPConnection.Error.requestFailed { }
        await checkIdle(stream)
    }

    @Test func disconnectWhilePublishingDoesNotAdoptUnconfirmedTarget() async throws {
        let connection = RTMPConnection()
        defer { withExtendedLifetime(connection) {} }
        let stream = RTMPStream(connection: connection)
        let first = try await start(stream)
        await stream.closeForTransport(underlyingError: nil)
        let next = try await start(stream, id: 2)
        do { _ = try await first.value; Issue.record("斷線不可成功") }
        catch RTMPStream.Error.connectionLost { }
        #expect(await stream.readyState == .publish)
        #expect(await stream.hasResumeTarget == false)
        next.cancel()
        do { _ = try await next.value; Issue.record("取消不可成功") }
        catch is CancellationError { }
        await checkIdle(stream)
    }

    @Test func timeoutReleasesResources() async throws {
        let connection = RTMPConnection(requestTimeout: 50)
        defer { withExtendedLifetime(connection) {} }
        let stream = RTMPStream(connection: connection)
        do {
            _ = try await stream.publishAttempt("test", type: .live) { _ in RTMPResponse(status: nil, arguments: [1.0]) }
            Issue.record("未回覆應逾時")
        } catch RTMPStream.Error.requestTimedOut { }
        await checkIdle(stream)
    }

    @Test func cancellationAndCloseDoNotWaitForUnpublish() async throws {
        let connection = RTMPConnection()
        defer { withExtendedLifetime(connection) {} }
        let stream = RTMPStream(connection: connection)
        let first = try await start(stream)
        first.cancel()
        do { _ = try await first.value; Issue.record("取消不可成功") }
        catch is CancellationError { }
        await checkIdle(stream)
        let next = try await start(stream, id: 2)
        _ = try await stream.close()
        do { _ = try await next.value; Issue.record("停止不可成功") }
        catch is CancellationError { }
        await checkIdle(stream)
    }

    @Test func failedResumeKeepsConfirmedTarget() async throws {
        let connection = RTMPConnection()
        defer { withExtendedLifetime(connection) {} }
        let stream = RTMPStream(connection: connection)
        let initial = try await start(stream)
        await status(stream, success: true)
        _ = try await initial.value
        #expect(await stream.readyState == .publishing)
        #expect(stream.outgoing.isRunning)
        await stream.dispatch(.reset)
        let retry = try await start(stream, id: 2)
        await status(stream, id: 2, success: false)
        do { _ = try await retry.value; Issue.record("續播拒絕不可成功") }
        catch RTMPStream.Error.requestFailed { }
        await checkIdle(stream, resumable: true)
        let interrupted = try await start(stream, id: 3)
        await stream.closeForTransport(underlyingError: nil)
        do { _ = try await interrupted.value; Issue.record("斷線不可成功") }
        catch RTMPStream.Error.connectionLost { }
        await checkIdle(stream, resumable: true)
        let stopped = try await start(stream, id: 4)
        _ = try await stream.close()
        do { _ = try await stopped.value; Issue.record("停止不可成功") }
        catch is CancellationError { }
        await checkIdle(stream)
    }
}
