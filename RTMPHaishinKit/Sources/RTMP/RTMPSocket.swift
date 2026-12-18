import Foundation
import HaishinKit
import Network

struct FirstMediaSend: Sendable {
    enum Kind: String, Sendable { case audio, video }
    struct Marker: Sendable {
        let kind: Kind
        let endOffset: Int
        let wireBytes: Int
    }
    private var pending: [Marker] = []

    mutating func enqueue(_ kind: Kind, completed: Int, queued: Int, wireBytes: Int) {
        pending.append(.init(kind: kind, endOffset: completed + queued, wireBytes: wireBytes))
    }

    mutating func popCompleted(_ bytes: Int) -> Marker? {
        guard let first = pending.first, bytes >= first.endOffset else { return nil }
        return pending.removeFirst()
    }
}

final actor RTMPSocket {
    private var pendingMedia = FirstMediaSend()
    static let defaultWindowSizeC = Int(UInt16.max)
    static let maxQueueBytesOut = 2 * 1024 * 1024
    /// 單次 NWConnection.send 的內容上限（Apple 對單一 content 的軟性限制）。
    private static let sendChunkSize = 256 * 1024

    enum Error: Swift.Error {
        case invalidState
        case endOfStream
        case connectionTimedOut
        case connectionNotEstablished(_ error: NWError?)
    }

    var onLog: (@Sendable (RTMPLogEvent) -> Void)?
    /// The most recent recv error that caused the receive loop to stop.
    /// Exposed so RTMPConnection can propagate the real error to streams.
    private(set) var lastRecvError: NWError?
    /// True when the receive loop ended with a clean TCP EOF (`content == nil`,
    /// no `NWError`). Lets RTMPConnection distinguish "peer closed" from a
    /// transport fault without synthesizing a blank `Connect.Failed`.
    private(set) var didEndStream = false
    /// 第一個終止原因，後續清理不覆蓋。
    private(set) var terminationReason: String?
    private var timeout: UInt64 = 15
    private var connectStarted: TimeInterval = 0
    private var connectPhase = "starting"

    private var connectTiming: String {
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - connectStarted) * 1000)
        return "lastState=\(connectPhase) elapsedMs=\(elapsed) timeoutSec=\(timeout)"
    }
    private var connected = false
    private var windowSizeC = RTMPSocket.defaultWindowSizeC
    private var securityLevel: StreamSocketSecurityLevel = .none
    private var totalBytesIn = 0
    private var totalBytesOut = 0
    private var sendGeneration: UInt64 = 0
    private var failedBatchBytes = 0
    private var completedBatches = 0
    private var failedBatches = 0
    private var lastCompletionMilliseconds: Double?

    /// 由 actor 取得一致快照，無逐封包日誌開銷。
    func transportDiagnostics() -> RTMPTransportDiagnostics {
        .init(generation: sendGeneration, queuedBytes: sendQueue.totalBytes,
              completedBytes: totalBytesOut, failedBatchBytes: failedBatchBytes,
              completedBatches: completedBatches, failedBatches: failedBatches,
              lastCompletionMilliseconds: lastCompletionMilliseconds)
    }
    private var parameters: NWParameters = .tcp
    private var connection: NWConnection? {
        didSet {
            oldValue?.viabilityUpdateHandler = nil
            oldValue?.stateUpdateHandler = nil
            oldValue?.forceCancel()
        }
    }
    /// Ring-buffer style pending-send queue: segmented deque with a head cursor.
    /// O(1) enqueue/dequeue, no Data compaction churn.
    private struct SendQueue {
        private var segments: [Data] = []
        private var headIndex = 0
        private var headOffset = 0

        var isEmpty: Bool {
            return headIndex >= segments.count
        }

        var totalBytes: Int {
            guard headIndex < segments.count else { return 0 }
            var total = 0
            for i in headIndex..<segments.count {
                total += segments[i].count
            }
            return total - headOffset
        }

        mutating func append(_ data: Data) {
            segments.append(data)
        }

        /// Returns up to `maxBytes` from the front without consuming.
        func peek(maxBytes: Int) -> Data {
            guard headIndex < segments.count else { return Data() }
            var result = Data()
            result.reserveCapacity(min(maxBytes, totalBytes))
            var remaining = maxBytes
            var i = headIndex
            var offset = headOffset
            while remaining > 0 && i < segments.count {
                let segment = segments[i]
                let available = segment.count - offset
                let take = min(available, remaining)
                result.append(segment.subdata(in: offset..<offset + take))
                remaining -= take
                if take == available {
                    i += 1
                    offset = 0
                } else {
                    offset += take
                }
            }
            return result
        }

        /// Advances the cursor past `bytes` after the send is confirmed.
        mutating func consume(_ bytes: Int) {
            var remaining = bytes
            while remaining > 0 && headIndex < segments.count {
                let segment = segments[headIndex]
                let available = segment.count - headOffset
                let take = min(available, remaining)
                headOffset += take
                remaining -= take
                if headOffset >= segment.count {
                    headIndex += 1
                    headOffset = 0
                }
            }
            // Compact consumed prefix to bound memory.
            if 16 < headIndex {
                segments.removeFirst(headIndex)
                headIndex = 0
                headOffset = 0
            }
        }

        mutating func removeAll() {
            segments.removeAll()
            headIndex = 0
            headOffset = 0
        }
    }

    private var sendQueue = SendQueue()
    private var isSending = false
    private var qualityOfService: DispatchQoS = .userInitiated
    private var continuation: CheckedContinuation<Void, any Swift.Error>?
    private var drainWaiters = RTMPDrainWaiters()
    /// Receive continuation feeding the `recv()` AsyncStream. Kept so the
    /// callback-driven receive loop can yield/finish and close() can tear down.
    private var receiveContinuation: AsyncStream<Data>.Continuation?
    /// Guards the recursive receive callback: once a receive errors / the
    /// consumer terminates / the socket closes, no further `receive` is armed.
    private var isReceiveStopped = false
    private lazy var networkQueue = DispatchQueue(label: "com.haishinkit.HaishinKit.RTMPSocket.network", qos: qualityOfService)

    /// Non-isolated congestion signal the raw-frame intake path reads to drop
    /// frames *before* encoding. The socket is the only writer; it publishes
    /// `sendQueue.totalBytes` after every enqueue/dequeue.
    private var backpressureSignal: SocketBackpressure?

    func setBackpressureSignal(_ signal: SocketBackpressure) {
        backpressureSignal = signal
        signal.update(queueBytes: sendQueue.totalBytes)
    }

    init() {
    }

    init(qualityOfService: DispatchQoS, securityLevel: StreamSocketSecurityLevel) {
        self.qualityOfService = qualityOfService
        switch securityLevel {
        case .ssLv2, .ssLv3, .tlSv1, .negotiatedSSL:
            parameters = .tls
        default:
            parameters = .tcp
        }
    }

    var RTMPURL: String = "example.com"
    var RTMPPort: Int = 1935

    func connect(_ name: String, port: Int) async throws {
        guard !connected else {
            throw Error.invalidState
        }
        sendQueue.removeAll()
        isSending = false
        totalBytesIn = 0
        totalBytesOut = 0
        pendingMedia = FirstMediaSend()
        sendGeneration &+= 1
        failedBatchBytes = 0
        completedBatches = 0
        failedBatches = 0
        lastCompletionMilliseconds = nil
        terminationReason = nil
        lastRecvError = nil
        didEndStream = false
        isReceiveStopped = true
        receiveContinuation?.finish()
        receiveContinuation = nil
        backpressureSignal?.reset()
        do {
            let connection = NWConnection(to: NWEndpoint.hostPort(host: .init(name), port: .init(integerLiteral: NWEndpoint.Port.IntegerLiteralType(port))), using: parameters)
            self.connection = connection
            self.RTMPURL = name
            self.RTMPPort = port

            try await withCheckedThrowingContinuation { (checkedContinuation: CheckedContinuation<Void, Swift.Error>) in
                self.continuation = checkedContinuation
                connectStarted = ProcessInfo.processInfo.systemUptime
                connectPhase = "starting"
                let generation = sendGeneration
                Task {
                    try? await Task.sleep(nanoseconds: timeout * 1_000_000_000)
                    guard generation == sendGeneration, let continuation else {
                        return
                    }
                    onLog?(.init(level: .error, message: "Socket connect timeout", detail: connectTiming, always: true))
                    continuation.resume(throwing: Error.connectionTimedOut)
                    self.continuation = nil
                    close()
                }
                connection.stateUpdateHandler = { state in
                    Task { await self.stateDidChange(to: state, generation: generation) }
                }
                connection.viabilityUpdateHandler = { viability in
                    Task { await self.viabilityDidChange(to: viability) }
                }
                connection.start(queue: networkQueue)
            }
        } catch {
            throw error
        }
    }

    func send(_ data: Data, firstMedia: FirstMediaSend.Kind? = nil) {
        guard !data.isEmpty else {
            return
        }
        guard connected else {
            onLog?(.init(level: .warn, message: "Send dropped: not connected \(RTMPURL):\(RTMPPort)", detail: "size=\(data.count)", always: true))
            return
        }

        // OOM guard — should be unreachable. The raw-frame intake path
        // (SocketBackpressure) stops encoder production well before the queue
        // approaches this bound. The limit scales with video bitrate (keyframe
        // budget) via SocketBackpressure; the static value is the floor.
        // Keeping a hard cap protects against encoder-throttle bugs.
        let oomGuardLimit = backpressureSignal?.oomGuardLimit ?? Self.maxQueueBytesOut
        if sendQueue.totalBytes + data.count > oomGuardLimit {
            // OOM 防護：佇列已達動態上限。此時若只丟這筆，後續封包會缺少前導
            // （SPS/PPS、type-0 header、參考幀），下游會解出壞畫面；因此改為
            // 關閉 transport，讓上游走重連路徑重建乾淨的解碼點。上限本身由
            // backpressureSignal.oomGuardLimit 依 bitrate / GOP 動態縮放。
            onLog?(.init(level: .error, message: "OOM guard: closing transport to preserve media continuity", detail: "size=\(data.count) queue=\(sendQueue.totalBytes) limit=\(oomGuardLimit)", always: true))
            close()
            return
        }

        sendQueue.append(data)
        if let firstMedia {
            // consume 在成功回呼才執行，totalBytes 已包含傳送中的資料。
            pendingMedia.enqueue(firstMedia, completed: totalBytesOut, queued: sendQueue.totalBytes, wireBytes: data.count)
        }
        backpressureSignal?.update(queueBytes: sendQueue.totalBytes)
        if !isSending {
            sendNextChunk()
        }
    }


    /// Arms exactly one NWConnection.receive at a time. The completion handler
    /// runs on `networkQueue` and hops back to this actor via `didReceive`,
    /// which re-arms the next receive — the same recursive-callback cadence as
    /// the send side (`sendNextChunk` → `didSendChunk` → `sendNextChunk`).
    /// Exactly one outstanding receive is the contract NWConnection expects;
    /// no continuations are created, so there is nothing to leak on close.
    private func armNextReceive() {
        guard !isReceiveStopped, let connection else {
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: windowSizeC) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            Task { await self.didReceive(content: content, isComplete: isComplete, error: error) }
        }
    }

    private func didReceive(content: Data?, isComplete: Bool, error: NWError?) async {
        guard !isReceiveStopped else {
            return
        }
        if let error {
            // 這裡就是所有 recv error 的集中點
            isReceiveStopped = true
            lastRecvError = error
            if terminationReason == nil { terminationReason = "receiveError: \(error)" }
            logger.error("recv error:", error)
            onLog?(.init(level: .error, message: "recv error", detail: "\(error)", always: true))
            receiveContinuation?.finish()
            return
        }
        if let content {
            totalBytesIn += content.count
            onLog?(.init(level: .trace, message: "Socket recv", detail: "size=\(content.count) totalIn=\(totalBytesIn)"))
            receiveContinuation?.yield(content)
        }
        if isComplete {
            // EOF 可以帶最後一段資料；先交付資料才終止。
            isReceiveStopped = true
            didEndStream = true
            if terminationReason == nil { terminationReason = "peerEOF" }
            logger.info("recv end of stream")
            onLog?(.init(level: .info, message: "recv end of stream", detail: "totalIn=\(totalBytesIn)", always: true))
            receiveContinuation?.finish()
            return
        }
        guard connected else {
            receiveContinuation?.finish()
            return
        }
        armNextReceive()
    }

    private func stopReceive() {
        isReceiveStopped = true
        receiveContinuation?.finish()
        receiveContinuation = nil
    }

    func recv() -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        receiveContinuation = continuation
        isReceiveStopped = false
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            Task { await self.stopReceive() }
        }
        armNextReceive()
        return stream
    }

    /// 等待送出佇列排空。**有界**：連線若已死透（例如 App 被暫停後 socket 被
    /// 系統拆掉），最後一次的送出完成可能永遠不會回報（`didSendChunk` 不觸發），
    /// 而唯一會釋放等待者的 `close()` 又排在 `RTMPConnection.close()` 的
    /// `drain()` **之後** → 兩者互等、永久卡死，連線 close 走不到
    /// `state = .disconnected`，上層停止流程也跟著卡住。
    /// 逾時後自行釋放等待者，讓 close() 得以繼續收尾。
    func drain(timeout: UInt64 = 2) async {
        guard connected else { return }
        guard !sendQueue.isEmpty || isSending else { return }
        let deadline = timeout * 1_000_000_000
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            drainWaiters.append(c)
            Task {
                try? await Task.sleep(nanoseconds: deadline)
                self.forceDrainTimeout()
            }
        }
    }

    /// 送出排空逾時：記錄並釋放等待者，避免死連線讓 close() 卡住。
    private func forceDrainTimeout() {
        guard 0 < drainWaiters.count else { return }
        onLog?(.init(level: .warn, message: "Socket drain timed out; proceeding to close", detail: "queuedBytes=\(sendQueue.totalBytes) isSending=\(isSending)", always: true))
        drainWaiters.finish()
    }

    func close(_ error: NWError? = nil) {
        if terminationReason == nil {
            terminationReason = error.map { "transportError: \($0)" } ?? "localClose"
        }
        sendGeneration &+= 1
        drainWaiters.finish()
        guard connection != nil else {
            return
        }
        if let continuation {
            continuation.resume(throwing: Error.connectionNotEstablished(error))
            self.continuation = nil
        }
        
        onLog?(.init(level: .info, message: "Socket close", detail: "error=\(error.map{"\($0)"} ?? "nil") totalBytesIn=\(totalBytesIn) totalBytesOut=\(totalBytesOut)", always: true))
        connected = false
        isSending = false
        sendQueue.removeAll()
        stopReceive()
        backpressureSignal?.reset()
        connection = nil
        continuation = nil
    }

    func setOnLog(_ handler: @Sendable @escaping (RTMPLogEvent) -> Void) {
        onLog = handler
    }

    private func stateDidChange(to state: NWConnection.State, generation: UInt64) {
        guard generation == sendGeneration else { return }
        switch state {
        case .ready:
            connectPhase = "ready"
            logger.info("Connection is ready.")
            onLog?(.init(level: .info, message: "Socket ready \(RTMPURL):\(RTMPPort)", detail: "totalBytesIn=\(totalBytesIn) totalBytesOut=\(totalBytesOut) buffer=\(sendQueue.totalBytes) \(connectTiming)", always: true))
            connected = true
            self.continuation?.resume()
            self.continuation = nil
        case .waiting(let error):
            connectPhase = "waiting"
            logger.warn("Connection waiting:", error)
            onLog?(.init(level: .warn, message: "Socket waiting \(RTMPURL):\(RTMPPort)", detail: "\(error)", always: true))
        case .setup:
            connectPhase = "setup"
            logger.debug("Connection is setting up.")
        case .preparing:
            connectPhase = "preparing"
            logger.debug("Connection is preparing.")
        case .failed(let error):
            logger.warn("Connection failed:", error)
            onLog?(.init(level: .error, message: "Socket failed", detail: "\(error)", always: true))
            close(error)
        case .cancelled:
            logger.info("Connection cancelled.")
            onLog?(.init(level: .info, message: "Socket cancelled", always: true))
            close(NWError.posix(.ECONNABORTED))


        @unknown default:
            logger.error("Unknown connection state.")
        }
    }

    private func viabilityDidChange(to viability: Bool) {
        logger.info("Connection viability changed to ", viability)
        onLog?(.init(level: .info, message: "Socket viability changed", detail: "viability=\(viability)", always: true))
    }

    private func sendNextChunk() {
        guard let connection else {
            isSending = false
            sendQueue.removeAll()
            return
        }
        // Coalesce up to sendChunkSize bytes across multiple queued messages
        // into one send. Sending one RTMP message at a time serializes
        // throughput on the per-send round-trip (encode → send → completion →
        // next), which makes the queue grow even on a healthy link: audio
        // frames (~1KB) and video frames (~10KB) each pay the full send latency
        // (~60-100 sends/s at 60fps). Batching cuts that to a handful of sends
        // per second while the queue still drains in 256KB steps, so the
        // NetworkMonitor/backpressure view of congestion stays accurate.
        let chunk = sendQueue.peek(maxBytes: Self.sendChunkSize)
        guard !chunk.isEmpty else {
            isSending = false
            return
        }
        isSending = true
        let generation = sendGeneration
        let started = DispatchTime.now().uptimeNanoseconds
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            Task { await self.didSendChunk(chunk.count, error: error, generation: generation, started: started) }
        })
    }

    private func didSendChunk(_ size: Int, error: NWError?, generation: UInt64, started: UInt64) {
        // 關閉或重連後的舊 completion 不得消耗新佇列或污染新統計。
        guard generation == sendGeneration, connection != nil else { return }
        lastCompletionMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        isSending = false
        if let error {
            failedBatches += 1
            failedBatchBytes += size
            onLog?(.init(level: .error, message: "Failed to send data", detail: "\(error) failedBatchBytes=\(size)", always: true))
            close(error)
            return
        }
        totalBytesOut += size
        while let marker = pendingMedia.popCompleted(totalBytesOut) {
            onLog?(.init(level: .info, message: "Socket first media send completed",
                         detail: "kind=\(marker.kind.rawValue) wireBytes=\(marker.wireBytes) endOffset=\(marker.endOffset) totalBytesOut=\(totalBytesOut)", always: true))
        }
        completedBatches += 1
        sendQueue.consume(size)
        backpressureSignal?.update(queueBytes: sendQueue.totalBytes)
        if !sendQueue.isEmpty {
            sendNextChunk()
        } else {
            drainWaiters.finish()
        }
    }

}

extension RTMPSocket: NetworkTransportReporter {
    // MARK: NetworkTransportReporter
    func makeNetworkMonitor() async -> NetworkMonitor {
        return .init(self)
    }

    func makeNetworkTransportReport() -> NetworkTransportReport {
        return .init(queueBytesOut: sendQueue.totalBytes, totalBytesIn: totalBytesIn, totalBytesOut: totalBytesOut)
    }
}
