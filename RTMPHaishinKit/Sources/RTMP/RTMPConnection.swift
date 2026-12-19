import AVFoundation
import Combine
import Foundation
import HaishinKit
import Network

/// File-level constant to avoid lazy static init recursion on cooperative thread.
private let kRTMPSupportedProtocols: Set<String> = ["rtmp", "rtmps"]

// MARK: -
/// The RTMPConnection class create a two-way RTMP connection.
public actor RTMPConnection: HaishinKit.NetworkConnection {
    /// The error domain code.
    public enum Error: Swift.Error {
        /// An invalid internal stare.
        case invalidState
        /// The command isn't supported.
        case unsupportedCommand(_ command: String)
        /// The connection operation timed out.
        case connectionTimedOut
        /// The general socket error.
        case socketErrorOccurred(_ error: (any Swift.Error)?)
        /// The requested operation timed out.
        case requestTimedOut
        /// A request fails.
        case requestFailed(response: RTMPResponse)
        /// Max reconnect attempts reached.
        case reconnectFailed
    }

    /// The default time to wait for TCP/IP Handshake done.
    public static let defaultTimeout: Int = 15 // sec
    /// The default time to wait for each RTMP handshake stage (waiting S0S1 / S2).
    public static let defaultHandshakeTimeout: Int = 10 // sec
    /// The default network's window size for RTMPConnection.
    public static let defaultWindowSizeS: Int64 = 250000
    /// The default capsEx value for E-RTMP compatibility.
    public static let defaultCapsEx: Int = 0x01
    /// Whether enhanced RTMP (E-RTMP) features are enabled by default.
    public static let defaultUseEnhancedRTMP: Bool = true
    /// The supported fourCcList.
    public static let supportedFourCcList = [RTMPVideoFourCC.hevc.description, RTMPAudioFourCC.opus.description]
    /// The default RTMP port is 1935.
    public static let defaultPort: Int = 1935
    /// The default RTMPS port is 443.
    public static let defaultSecurePort: Int = 443
    /// The default flashVer is FMLE/3.0 (compatible; FMSc/1.0).
    public static let defaultFlashVer: String = "FMLE/3.0 (compatible; FMSc/1.0)"
    /// The default chunk size for RTMPConnection.
    public static let defaultChunkSizeS: Int = 1024 * 8
    /// The default capabilities for RTMPConnection.
    public static let defaultCapabilities: Int = 239
    /// The default object encoding for RTMPConnection class.
    public static let defaultObjectEncoding: RTMPObjectEncoding = .amf0
    /// The default an rtmp request time out value (ms).
    ///
    /// App 進入 .inactive／背景瞬間 iOS 可能暫停收包，3s 常來不及處理
    /// createStream 的 `_result` 而誤判逾時；放寬到 8s 讓短暫的前後景轉換被吸收
    /// （正常回覆仍在毫秒級，不影響正常延遲）。
    public static let defaultRequestTimeout: UInt64 = 8000
    /// The default max reconnect attempts.
    public static let defaultMaxReconnectAttempts: Int = 5
    /// The default reconnect base delay in seconds.
    public static let defaultReconnectBaseDelay: UInt64 = 1
    /// The default reconnect max delay in seconds.
    public static let defaultReconnectMaxDelay: UInt64 = 30
    /// Seconds between keepalive PingRequests while connected. Must stay well
    /// under the ~60s idle-flow reaping window of NAT / carrier gateways.
    public static let defaultKeepAliveInterval: UInt64 = 20
    /// Seconds to wait for a PongResponse before treating the link as dead.
    /// Only enforced after the server has proven it answers pings.
    public static let defaultKeepAlivePongTimeout: UInt64 = 5
    /// Consecutive unanswered pings after which pong-based death detection is
    /// disabled (server does not implement PingResponse). Pings keep being sent
    /// so the idle path stays warm; only the kill is disabled.
    public static let defaultMaxUnansweredPings: Int = 3
    /// The supported audio fourCc Information.
    public static let supportedAudioFourCcInfoMap: AMFObject = [
        RTMPAudioFourCC.opus.description: FourCcInfoMask.canEncode.rawValue
    ]
    /// The supported video fourCc Information.
    public static let supportedVideoFourCcInfoMap: AMFObject = [
        RTMPVideoFourCC.hevc.description: FourCcInfoMask.canDecode.rawValue | FourCcInfoMask.canEncode.rawValue
    ]
    private static let connectTransactionId = 1
    /// Consecutive 1s monitor intervals with zero bytes in AND out before the
    /// liveness watchdog forces the socket closed. 8s of total silence on a
    /// previously-active link is never normal for live RTMP (audio always
    /// flows at ~100kbps, so totalBytesOut advances every interval).
    private static let silentIntervalsThreshold = 8

    /**
     - NetStatusEvent#info.code for NetConnection
     - see: https://help.adobe.com/en_US/air/reference/html/flash/events/NetStatusEvent.html#NET_STATUS
     */
    public enum Code: String {
        case callBadVersion       = "NetConnection.Call.BadVersion"
        case callFailed           = "NetConnection.Call.Failed"
        case callProhibited       = "NetConnection.Call.Prohibited"
        case connectAppshutdown   = "NetConnection.Connect.AppShutdown"
        case connectClosed        = "NetConnection.Connect.Closed"
        case connectFailed        = "NetConnection.Connect.Failed"
        case connectIdleTimeOut   = "NetConnection.Connect.IdleTimeOut"
        case connectInvalidApp    = "NetConnection.Connect.InvalidApp"
        case connectNetworkChange = "NetConnection.Connect.NetworkChange"
        case connectRejected      = "NetConnection.Connect.Rejected"
        case connectSuccess       = "NetConnection.Connect.Success"

        public var level: String {
            switch self {
            case .callBadVersion:
                return "error"
            case .callFailed:
                return "error"
            case .callProhibited:
                return "error"
            case .connectAppshutdown:
                return "error"
            case .connectClosed:
                return "status"
            case .connectFailed:
                return "error"
            case .connectIdleTimeOut:
                return "status"
            case .connectInvalidApp:
                return "error"
            case .connectNetworkChange:
                return "status"
            case .connectRejected:
                return "error"
            case .connectSuccess:
                return "status"
            }
        }

        func status(_ description: String) -> RTMPStatus {
            return .init(code: rawValue, level: level, description: description)
        }
    }

    /// Connection state machine
    enum ConnectionState: Hashable {
        case uninitialized
        case connecting
        case versionSent
        case ackSent
        case handshakeDone
        case connected
        case disconnected
        case error

        func canTransition(to newState: ConnectionState) -> Bool {
            switch (self, newState) {
            case (.uninitialized, .connecting),
                 (.connecting, .versionSent),
                 (.versionSent, .ackSent),
                 (.ackSent, .handshakeDone),
                 (.handshakeDone, .connected),
                 (.connected, .disconnected),
                 (.disconnected, .connecting),
                 (.error, .connecting),
                 (_, .disconnected),
                 (_, .error):
                return true
            default:
                return false
            }
        }
    }

    /// Reconnection state events for consumer callback.
    public enum ReconnectState: Sendable {
        /// A reconnect attempt is starting.
        case started(attempt: Int, maxAttempts: Int)
        /// Reconnection succeeded.
        case succeeded
        /// Reconnection failed with an error.
        case failed(any Swift.Error)
        /// All reconnect attempts exhausted.
        case exhausted
    }

    enum SupportVideo: UInt16 {
        case unused = 0x0001
        case jpeg = 0x0002
        case sorenson = 0x0004
        case homebrew = 0x0008
        case vp6 = 0x0010
        case vp6Alpha = 0x0020
        case homebrewv = 0x0040
        case h264 = 0x0080
        case all = 0x00FF
    }

    enum SupportSound: UInt16 {
        case none = 0x0001
        case adpcm = 0x0002
        case mp3 = 0x0004
        case intel = 0x0008
        case unused = 0x0010
        case nelly8 = 0x0020
        case nelly = 0x0040
        case g711A = 0x0080
        case g711U = 0x0100
        case nelly16 = 0x0200
        case aac = 0x0400
        case speex = 0x0800
        case all = 0x0FFF
    }

    enum VideoFunction: UInt8 {
        case clientSeek = 1
    }

    enum FourCcInfoMask: Int {
        case canDecode = 0x01
        case canEncode = 0x02
        case canForward = 0x04
    }

    enum CapsEx: Int {
        case recoonect = 0x01
        case multitrack = 0x02
        case modEx = 0x04
        case timestampNanoOffset = 0x08
    }

    /// The URL of .swf.
    public let swfUrl: String?
    /// The URL of an HTTP referer.
    public let pageUrl: String?
    /// The name of application.
    public let flashVer: String
    /// The fourCcList for Enhancing NetConnection connect Command.
    public let fourCcList: [String]?
    /// The audio fourCc information for Enhancing NetConnection connect Command.
    public let audioFourCcInfoMap: AMFObject?
    /// The video fourCc information for Enhancing NetConnection connect Command.
    public let videoFourCcInfoMap: AMFObject?
    /// The capability flags for Enhancing NetConnection connect Command.
    public let capsEx: Int
    /// The time to wait for TCP/IP Handshake done.
    public let timeout: Int
    /// The time to wait for each RTMP handshake stage (waiting S0S1 / S2).
    public let handshakeTimeout: Int
    /// The RTMP request timeout value. Defaul value is 500 msec.
    public let requestTimeout: UInt64
    /// The outgoing RTMPChunkSize.
    public let chunkSize: Int
    /// The dispatchQos for socket.
    public let qualityOfService: DispatchQoS
    /// The URI passed to the Self.connect() method.
    public private(set) var uri: URL?
    /// The instance connected to server(true) or not(false).
    @Published public private(set) var connected = false
    /// The video codec FourCCs the server supports (parsed from connect response).
    public private(set) var serverSupportedVideoCodecs: Set<String> = []
    /// Whether auto-reconnect is enabled.
    public private(set) var isReconnectEnabled = false
    /// The max reconnect attempts.
    public let maxReconnectAttempts: Int
    /// The reconnect base delay in seconds.
    public let reconnectBaseDelay: UInt64
    /// The reconnect max delay in seconds.
    public let reconnectMaxDelay: UInt64
    /// The minimum log level forwarded to onLog. Trace/debug are filtered by default.
    public let minimumLogLevel: RTMPLogLevel
    /// Reconnection event callback for consumers (e.g. ReplyKIT) to coordinate media pipeline.
    public var onReconnectStateChanged: (@Sendable (ReconnectState) async -> Void)?
    /// Diagnostic log callback. ReplyKit can set this to receive real-time internal events.
    public private(set) var onLog: (@Sendable (RTMPLogEvent) -> Void)?

    /// Set the diagnostic log callback. Must be called with await from outside the actor.
    public func setOnLog(_ handler: (@Sendable (RTMPLogEvent) -> Void)?) {
        onLog = handler
    }

    var newTransaction: Int {
        currentTransactionId += 1
        return currentTransactionId
    }

    /// 取得目前 socket 的累計傳送診斷。
    /// - Returns: socket 不存在時為 nil。成功完成僅代表本機 Network.framework 完成處理。
    /// 建議每秒取樣並以 generation 分段，不逐幀呼叫；ACK 目前保持未知。
    public func transportDiagnostics() async -> RTMPTransportDiagnostics? {
        await socket?.transportDiagnostics()
    }

    private var socket: RTMPSocket?
    /// Non-isolated congestion signal shared with the socket (writer) and the
    /// streams (raw-frame intake readers). Owned here so it survives socket
    /// recreation across reconnects.
    nonisolated let backpressureSignal = SocketBackpressure()
    nonisolated(unsafe) private var loggerHandlerId: HaishinKitLogger.HandlerID?
    private var chunks: [UInt16: RTMPChunkMessageHeader] = [:]
    private var streams: [RTMPStream] = []
    private var sequence: Int64 = 0
    private var bandWidth: UInt32 = 0
    private var handshake: RTMPHandshake = .init()
    private var arguments: [(any Sendable)?] = []
    private var operations: [Int: CheckedContinuation<RTMPResponse, any Swift.Error>] = [:]
    private var inputBuffer = RTMPChunkBuffer()
    private var windowSizeC = RTMPConnection.defaultWindowSizeS {
        didSet {
            guard connected else {
                return
            }
            doOutput(.zero, chunkStreamId: .control, message: RTMPWindowAcknowledgementSizeMessage(size: UInt32(windowSizeC)))
        }
    }
    private var windowSizeS = RTMPConnection.defaultWindowSizeS
    private var outputBuffer = RTMPChunkBuffer()
    /// 連線層的輸出佇列（訊息已序列化成 Data）。世代（generation）用來標記
    /// 「連線輸出 epoch」：任何遺失（佇列滿 / consumer 終止）都會作廢整個 epoch，
    /// 使帶舊世代的 media 被拒絕。stream 送出前會記下此世代，重連後世代改變，
    /// 舊 stream 的恢復流程便無法誤傷新連線。
    private var outputQueue = RTMPOutputQueue<(Data, FirstMediaSend.Kind?)>()
    private var taggedAudio = false
    private var taggedVideo = false

    // 只標記第一筆編碼資料，略過 codec configuration 與交握。
    private func firstMediaKind(_ message: some RTMPMessage) -> FirstMediaSend.Kind? {
        if !taggedVideo, let video = message as? RTMPVideoMessage, video.payload.count >= 2 {
            let coded = video.isExHeader
                ? [RTMPVideoPacketType.codedFrames.rawValue, RTMPVideoPacketType.codedFramesX.rawValue].contains(video.packetType)
                : video.packetType == RTMPAVCPacketType.nal.rawValue
            if coded { taggedVideo = true; return .video }
        }
        if !taggedAudio, let audio = message as? RTMPAudioMessage, audio.payload.count >= 2 {
            let coded = audio.codec == .exheader
                ? (audio.payload[0] & 0x0f) == RTMPAudioPacketType.codedFrames.rawValue
                : audio.codec == .aac && audio.payload[1] == RTMPAACPacketType.raw.rawValue
            if coded { taggedAudio = true; return .audio }
        }
        return nil
    }
    /// 目前連線輸出 epoch。重連/換 socket 前會遞增，讓失敗路徑無法沿用新連線。
    var outputGeneration: UInt64 { outputQueue.generation }
    private let authenticator = RTMPAuthenticator()
    private var networkMonitor: NetworkMonitor?
    private var statusContinuation: AsyncStream<RTMPStatus>.Continuation?
    private var currentTransactionId = RTMPConnection.connectTransactionId
    private var state: ConnectionState = .uninitialized {
        didSet {
            logger.info(oldValue, "=>", state)
            connected = (state == .connected)
            log(.info, "State: \(oldValue) => \(state)", always: true)
        }
    }
    private var command: String = ""
    /// close 在 await 期間仍可能收到 EOF；阻止重複收尾與重連。
    private var isClosing = false
    /// 同一世代維持連線 60 秒後恢復重試額度；不代表遠端解碼成功。
    private var reconnectBudgetTask: Task<Void, Never>?
    private var reconnectAttempts = 0
    private var isReconnecting = false
    private var reconnectionTask: Task<Void, Never>?
    private var initialConnect: Task<RTMPResponse, Swift.Error>?
    private var initialID: UUID?
    private var stopGeneration: UInt64 = 0
    /// Monotonic token identifying the current connect attempt. A connect
    /// timeout timer captures the value and only fires if it still matches, so
    /// a stale timer from a previous attempt can never tear down a newer one.
    private var connectGeneration = 0
    /// Monotonic token for the current handshake stage. Re-armed on each state
    /// transition; a stale stage timer only fires if its token still matches.
    private var connectStageToken = 0
    // 每次連線獨立統計；涵蓋 connect 及有界的發布啟動視窗，避免媒體流刷屏。
    private var startupDiagnosticDeadline: TimeInterval = 0
    private var connectDiagnosticEvents = 0
    private var connectReceivedBytes = 0
    private var connectParsedMessages = 0

    /// 直接走 connection.onLog，略過最低等級；不記錄原始 payload、URL 或金鑰。
    /// 逐筆最多 192 筆，timeout 摘要另外強制輸出，保留失敗現場。
    private func logConnectDiagnostic(_ stage: String, detail: String, force: Bool = false) {
        guard force || state == .handshakeDone || (state == .connected && ProcessInfo.processInfo.systemUptime < startupDiagnosticDeadline) else { return }
        guard force || connectDiagnosticEvents < 192 else { return }
        connectDiagnosticEvents += 1
        log(.info, "Connect diagnostic: \(stage)",
            detail: "generation=\(connectGeneration) \(detail)", always: true)
    }

    /// 開啟發布啟動診斷視窗，不重設連線總筆數上限；不接受使用者命令或金鑰。
    func beginStartupDiagnostics() {
        startupDiagnosticDeadline = ProcessInfo.processInfo.systemUptime + 30
    }

    /// 命令逾時快照；傳送完成只代表本機 socket 回呼，不代表伺服器確認。
    private func logCommandTimeout(transaction: Int) async {
        let generation = connectGeneration
        let transport = await socket?.transportDiagnostics()
        guard generation == connectGeneration else { return }
        logConnectDiagnostic("command timeout", detail: "txn=\(transaction) state=\(state) receivedBytes=\(connectReceivedBytes) messages=\(connectParsedMessages) bufferedBytes=\(inputBuffer.remaining) chunkSize=\(chunkSizeC) pendingTransactions=\(operations.keys.sorted())", force: true)
        for (csid, header) in chunks.sorted(by: { $0.key < $1.key }).prefix(16) {
            logConnectDiagnostic("pending chunk", detail: "csid=\(csid) type=\(header.messageTypeId) received=\(header.receivedPayloadBytes) expected=\(header.messageLength)", force: true)
        }
        if let transport {
            logConnectDiagnostic("transport", detail: "socketGeneration=\(transport.generation) queuedBytes=\(transport.queuedBytes) completedBytes=\(transport.completedBytes) failedBatchBytes=\(transport.failedBatchBytes) completedBatches=\(transport.completedBatches) failedBatches=\(transport.failedBatches)", force: true)
        }
    }

    /// Liveness watchdog state: consecutive 1s monitor intervals where neither
    /// totalBytesIn nor totalBytesOut moved. A silently dead link (half-open
    /// TCP, radio drop) never errors NWConnection, so the recv loop would block
    /// forever and no reconnect would ever fire — this forces the socket closed
    /// so the recv loop exits and the existing reconnect path runs.
    private var silentIntervals = 0
    /// 最近一次監控觀測到接收量增加的單調時間；nil 表示本次連線尚未觀測。
    private var lastInboundActivityUptime: TimeInterval?
    private var lastActivityBytesIn = 0
    private var lastActivityBytesOut = 0
    private var hasSeenActivity = false

    /// Keepalive configuration. An RTMP User Control PingRequest is sent every
    /// `keepAliveInterval` seconds while connected: it keeps the NAT/carrier
    /// path warm (an idle TCP flow can be reaped at ~60s) and, once the server
    /// answers with a PongResponse, gives a positive liveness signal that
    /// detects a half-open link even when the app has nothing to publish.
    public let keepAliveInterval: UInt64
    public let keepAlivePongTimeout: UInt64
    public let maxUnansweredPings: Int
    private var keepAliveTask: Task<Void, Never>?
    /// Pure, unit-testable state machine (see RTMPKeepAlive.swift).
    private var keepAlive = RTMPKeepAlive()

    /// Creates a new connection with E-RTMP command parameters.
    ///
    /// You can specify the fourCcList parameter of the connect command defined in E-RTMP.
    /// In some RTMP server implementations where these parameters are not supported, you can work around the issue by specifying them as shown below.
    ///
    /// ## Example code:
    /// ```swift
    /// // Disable E-RTMP for servers that don't support it
    /// let connection = RTMPConnection(useEnhancedRTMP: false)
    /// ```
    public init(
        swfUrl: String? = nil,
        pageUrl: String? = nil,
        flashVer: String = RTMPConnection.defaultFlashVer,
        useEnhancedRTMP: Bool = RTMPConnection.defaultUseEnhancedRTMP,
        fourCcList: [String]? = RTMPConnection.supportedFourCcList,
        videoFourCcInfoMap: AMFObject? = RTMPConnection.supportedVideoFourCcInfoMap,
        audioFourCcInfoMap: AMFObject? = RTMPConnection.supportedAudioFourCcInfoMap,
        capsEx: Int = RTMPConnection.defaultCapsEx,
        timeout: Int = RTMPConnection.defaultTimeout,
        handshakeTimeout: Int = RTMPConnection.defaultHandshakeTimeout,
        requestTimeout: UInt64 = RTMPConnection.defaultRequestTimeout,
        chunkSize: Int = RTMPConnection.defaultChunkSizeS,
        qualityOfService: DispatchQoS = .userInitiated,
        isReconnectEnabled: Bool = false,
        maxReconnectAttempts: Int = RTMPConnection.defaultMaxReconnectAttempts,
        reconnectBaseDelay: UInt64 = RTMPConnection.defaultReconnectBaseDelay,
        reconnectMaxDelay: UInt64 = RTMPConnection.defaultReconnectMaxDelay,
        keepAliveInterval: UInt64 = RTMPConnection.defaultKeepAliveInterval,
        keepAlivePongTimeout: UInt64 = RTMPConnection.defaultKeepAlivePongTimeout,
        maxUnansweredPings: Int = RTMPConnection.defaultMaxUnansweredPings,
        minimumLogLevel: RTMPLogLevel = .info) {
        self.swfUrl = swfUrl
        self.pageUrl = pageUrl
        self.flashVer = flashVer
        self.timeout = timeout
        self.handshakeTimeout = handshakeTimeout
        self.fourCcList = useEnhancedRTMP ? fourCcList : nil
        self.videoFourCcInfoMap = useEnhancedRTMP ? videoFourCcInfoMap : nil
        self.audioFourCcInfoMap = useEnhancedRTMP ? audioFourCcInfoMap : nil
        self.capsEx = useEnhancedRTMP ? capsEx : 0
        self.requestTimeout = requestTimeout
        self.chunkSize = chunkSize
        self.qualityOfService = qualityOfService
        self.isReconnectEnabled = isReconnectEnabled
        self.maxReconnectAttempts = maxReconnectAttempts
        self.reconnectBaseDelay = reconnectBaseDelay
        self.reconnectMaxDelay = reconnectMaxDelay
        self.keepAliveInterval = keepAliveInterval
        self.keepAlivePongTimeout = keepAlivePongTimeout
        self.maxUnansweredPings = maxUnansweredPings
        self.minimumLogLevel = minimumLogLevel
        // 最早註冊 logger 轉送：catch mixer/codec 的啟動期一發性日誌
        // （例如音訊軌來源格式），不必等 connect。
        registerLoggerForwarding(minimumLogLevel)
    }

    deinit {
        // Swift 6 strict：actor 的 deinit 是 nonisolated，不能存取 actor-isolated
        // 屬性（outputContinuation/reconnectionTask/streams 的清理已由 close() 完成）。
        // 這裡只做 nonisolated 的全域 logger 解除。
        unregisterLoggerForwarding()
    }

    /// Calls a command or method on RTMP Server.
    public func call(_ commandName: String, arguments: (any Sendable)?...) async throws -> RTMPResponse {
        guard connected else {
            throw Error.invalidState
        }
        return try await withCheckedThrowingContinuation { continutation in
            let message = RTMPCommandMessage(
                streamId: 0,
                transactionId: newTransaction,
                objectEncoding: objectEncoding,
                commandName: commandName,
                commandObject: nil,
                arguments: arguments
            )
            let generation = connectGeneration
            Task {
                try? await Task.sleep(nanoseconds: requestTimeout * 1_000_000)
                guard generation == connectGeneration,
                      let operation = operations.removeValue(forKey: message.transactionId) else {
                    return
                }
                log(.error, "Command timeout", detail: "cmd=\(commandName) txn=\(message.transactionId)", always: true)
                await logCommandTimeout(transaction: message.transactionId)
                operation.resume(throwing: Error.requestTimedOut)
            }
            operations[message.transactionId] = continutation
            if commandName == "createStream" { beginStartupDiagnostics() }
            let accepted = doOutput(.zero, chunkStreamId: .command, message: message)
            let safeName = ["createStream", "releaseStream", "FCPublish"].contains(commandName) ? commandName : "other"
            logConnectDiagnostic("command queued", detail: "cmd=\(safeName) txn=\(message.transactionId) payloadBytes=\(message.payload.count) acceptedBytes=\(accepted) outputGeneration=\(outputGeneration)")
        }
    }

    func sendCommand(_ commandName: String, arguments: (any Sendable)?...) throws {
        guard connected else {
            throw Error.invalidState
        }
        doOutput(.zero, chunkStreamId: .command, message: RTMPCommandMessage(
            streamId: 0,
            transactionId: 0,
            objectEncoding: objectEncoding,
            commandName: commandName,
            commandObject: nil,
            arguments: arguments
        ))
    }

    /// Enable or disable auto-reconnect.
    public func setReconnectEnabled(_ enabled: Bool) {
        isReconnectEnabled = enabled
        if !enabled {
            stopGeneration &+= 1
            reconnectionTask?.cancel()
            if reconnectAttempts > 0 { initialConnect?.cancel() }
        }
    }

    /// Set the reconnection state callback.
    /// - Parameter handler: Called when reconnection state changes (started, succeeded, failed, exhausted).
    public func setOnReconnectStateChanged(_ handler: (@Sendable (ReconnectState) async -> Void)?) {
        onReconnectStateChanged = handler
    }

    /// 首次連線的暫時性失敗在這裡等待重試。成功仍由呼叫端首次 publish；
    /// .succeeded / .exhausted 僅供已建立連線的背景恢復流程使用。
    public func connect(_ command: String, arguments: (any Sendable)?...) async throws -> RTMPResponse {
        guard !isClosing, initialConnect == nil, reconnectionTask == nil, !isReconnecting,
              state.canTransition(to: .connecting) else {
            throw Error.invalidState
        }
        guard let uri = URL(string: command), let scheme = uri.scheme, uri.host != nil, kRTMPSupportedProtocols.contains(scheme) else {
            throw Error.unsupportedCommand(command)
        }
        self.command = command
        self.uri = uri
        self.arguments = arguments
        isReconnecting = false
        reconnectAttempts = 0
        reconnectionTask?.cancel()
        reconnectionTask = nil
        try Task.checkCancellation()
        let id = UUID()
        initialID = id
        let task = Task {
            try await self.connectUntilReady { connection in
                try await connection.performConnect(command, arguments: arguments)
            }
        }
        initialConnect = task
        defer { initialConnect = nil; initialID = nil }
        do {
            return try await withTaskCancellationHandler {
                let result = try await task.value
                try Task.checkCancellation()
                guard connected, !isClosing else { throw Error.socketErrorOccurred(nil) }
                return result
            } onCancel: {
                task.cancel()
                Task { await self.cancelInitialConnect(id) }
            }
        } catch {
            if Task.isCancelled { await cancelInitialConnect(id) }
            throw error
        }
    }

    private func cancelInitialConnect(_ id: UUID) async {
        guard initialID == id else { return }
        try? await close()
    }

    static func canRetryConnect(_ error: any Swift.Error) -> Bool {
        switch error {
        case RTMPSocket.Error.connectionTimedOut, RTMPSocket.Error.endOfStream,
             Error.requestTimedOut, Error.connectionTimedOut:
            return true
        case let RTMPSocket.Error.connectionNotEstablished(cause):
            return cause.map { canRetryConnect($0) } ?? false
        case let Error.socketErrorOccurred(cause):
            return cause.map { canRetryConnect($0) } ?? false
        case let NWError.posix(code):
            return [.ETIMEDOUT, .ECONNRESET, .ECONNABORTED, .ECONNREFUSED,
                    .ENETDOWN, .ENETUNREACH, .EHOSTUNREACH, .ENETRESET, .EPIPE].contains(code)
        case NWError.dns:
            return true
        default:
            return false
        }
    }

    func connectUntilReady(_ attempt: @Sendable (isolated RTMPConnection) async throws -> RTMPResponse) async throws -> RTMPResponse {
        while true {
            try Task.checkCancellation()
            do {
                let response = try await attempt(self)
                try Task.checkCancellation()
                reconnectAttempts = 0
                return response
            } catch {
                try Task.checkCancellation()
                guard isReconnectEnabled, Self.canRetryConnect(error) else { throw error }
                if reconnectAttempts > 0 { await onReconnectStateChanged?(.failed(error)) }
                try Task.checkCancellation()
                guard isReconnectEnabled else { throw CancellationError() }
                guard reconnectAttempts < maxReconnectAttempts else { throw error }
                reconnectAttempts += 1
                let delay = min(reconnectBaseDelay << (reconnectAttempts - 1), reconnectMaxDelay)
                log(.info, "Initial connect retry", detail: "attempt=\(reconnectAttempts)/\(maxReconnectAttempts) delaySec=\(delay)", always: true)
                await onReconnectStateChanged?(.started(attempt: reconnectAttempts, maxAttempts: maxReconnectAttempts))
                try await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard isReconnectEnabled else { throw CancellationError() }
            }
        }
    }

    private func performConnect(_ command: String, arguments: [(any Sendable)?]) async throws -> RTMPResponse {
        try Task.checkCancellation()
        guard let uri = URL(string: command), let host = uri.host else {
            throw Error.unsupportedCommand(command)
        }
        self.uri = uri
        let secure = uri.scheme == "rtmps" || uri.scheme == "rtmpts"
        startupDiagnosticDeadline = 0
        connectDiagnosticEvents = 0
        connectReceivedBytes = 0
        connectParsedMessages = 0
        handshake.clear()
        chunks.removeAll()
        sequence = 0
        state = .connecting
        connectGeneration += 1
        let generation = connectGeneration
        logConnectDiagnostic("begin", detail: "oldBufferedBytes=\(inputBuffer.remaining)", force: true)
        chunkSizeC = RTMPChunkMessageHeader.chunkSize
        chunkSizeS = RTMPChunkMessageHeader.chunkSize
        currentTransactionId = Self.connectTransactionId
        socket = RTMPSocket(qualityOfService: qualityOfService, securityLevel: secure ? .negotiatedSSL : .none)
        await socket?.setBackpressureSignal(backpressureSignal)
        let logLevel = minimumLogLevel
        await socket?.setOnLog { [weak self, logLevel] event in
            // `always` events (socket lifecycle / faults) bypass the verbosity
            // filter so a production `minimumLogLevel = .warn` still gets the
            // connect/close/reconnect story. High-frequency events stay gated.
            guard event.always || event.level.severity >= logLevel.severity else {
                return
            }
            Task { [weak self] in
                guard let self else { return }
                await self.onLog?(event)
            }
        }
        networkMonitor = await socket?.makeNetworkMonitor()
        log(.info, "HaishinKit revision", detail: kHaishinKitRevision, always: true)
        // 把 HaishinKit logger（os_log 之外的 module logger）輸出轉送到
        // connection.onLog，讓 app 不需 Xcode 就能把 framework 內部日誌（如
        // 音訊軌來源格式、resync、stall 偵測）送到伺服器。close() 時解除。
        registerLoggerForwarding(logLevel)
        // 確認 log：connect 之後 framework 內部 `logger.*` 都會流經 onLog。
        log(.info, "HaishinKit.logger forwarding to onLog is active")
        // Fresh socket/monitor: clear liveness watchdog state so a brand-new
        // connection isn't flagged for a stall inherited from the previous one.
        silentIntervals = 0
        lastInboundActivityUptime = nil
        lastActivityBytesIn = 0
        lastActivityBytesOut = 0
        hasSeenActivity = false
        guard let socket, let networkMonitor else {
            throw Error.invalidState
        }
        try Task.checkCancellation()
        startOutputConsumer(socket)
        do {
            let result: RTMPResponse = try await withCheckedThrowingContinuation { continutation in
                // '[self]' 明示捕獲，避免 Xcode 27 的 #ImplicitStrongCapture 警告
                // （外層隱式強捕獲 self、內層 timeout Task 弱捕獲，兩者不一致）。
                Task { [self] in
                    guard generation == connectGeneration, !isClosing, state == .connecting else {
                        continutation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        log(.info, "TCP connecting", detail: "\(host):\(uri.port ?? (secure ? Self.defaultSecurePort : Self.defaultPort))", always: true)
                        try await socket.connect(host, port: uri.port ?? (secure ? Self.defaultSecurePort : Self.defaultPort))
                        guard generation == connectGeneration, !isClosing, state == .connecting else {
                            continutation.resume(throwing: CancellationError())
                            return
                        }
                    } catch {
                        guard generation == connectGeneration, !isClosing, state == .connecting else {
                            continutation.resume(throwing: CancellationError())
                            return
                        }
                        log(.error, "TCP connect failed", detail: "\(error)", always: true)
                        state = .error
                        continutation.resume(throwing: error)
                        return
                    }
                    do {
                        log(.info, "TCP connected, sending C0C1", always: true)
                        state = .versionSent
                        await socket.send(handshake.c0c1packet)
                        guard generation == connectGeneration, !isClosing, state == .versionSent else {
                            continutation.resume(throwing: CancellationError())
                            return
                        }
                        operations[Self.connectTransactionId] = continutation
                        // 分階段逾時：從等 S0S1 開始武裝，後續在 listen 的每次狀態
                        // 前進重裝（等 S2、等 connect 回應）。比單一整體逾時更能
                        // 區分卡在哪一階段，逾時訊息也帶上階段名。
                        armStageTimeout(generation: generation, stage: "waiting S0S1", seconds: handshakeTimeout)
                        for await data in await socket.recv() {
                            guard generation == connectGeneration, !isClosing else { return }
                            try await listen(data)
                        }
                        guard generation == connectGeneration else { return }
                        let endReason = await socket.terminationReason ?? "unknown"
                        log(.warn, "Receive loop ended", detail: "generation=\(generation) reason=\(endReason)", always: true)
                        guard !isClosing, endReason != "localClose" else { return }
                        await handleReceiveLoss("recvLoopEnded")
                    } catch {
                        guard generation == connectGeneration, !isClosing else { return }
                        log(.error, "Socket recv loop ended with error", detail: "\(error)", always: true)
                        await handleReceiveLoss("recvLoopError")
                    }
                }
            }
            Task {
                for await event in await networkMonitor.event {
                    dispatch(event)
                }
            }
            startKeepAlive()
            return result
        } catch let error as RTMPSocket.Error {
            // socket 建立/連線失敗：作廢輸出 epoch，讓後續 media 無法再入列。
            outputQueue.invalidate()
            throw error
        } catch let error as Error {
            switch error {
            case .requestFailed(let response):
                guard let status = response.status else {
                    throw error
                }
                if status.code == RTMPConnection.Code.connectRejected.rawValue {
                    switch authenticator.makeCommand(command, status: status) {
                    case .success(let command):
                        await socket.close()
                        return try await performConnect(command, arguments: arguments)
                    case .failure:
                        throw error
                    }
                } else {
                    throw error
                }
            default:
                throw error
            }
        } catch {
            throw error
        }
    }

    // MARK: Keepalive

    /// Starts the 1s-tick keepalive loop. Cancels any previous loop so a
    /// reconnect doesn't stack timers.
    private func startKeepAlive() {
        stopKeepAlive()
        keepAlive = RTMPKeepAlive(
            interval: Double(keepAliveInterval),
            pongTimeout: Double(keepAlivePongTimeout),
            maxUnansweredProbes: maxUnansweredPings
        )
        // Re-probe the new peer: a previous server that ignored pings must not
        // pin pong-based detection off for this connection.
        keepAlive.reset(now: Date())
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.tickKeepAlive()
            }
        }
    }

    private func stopKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
    }

    private func tickKeepAlive() async {
        guard state == .connected else {
            return
        }
        let now = Date()
        let generation = connectGeneration
        let beforeTick = keepAlive.diagnosticDescription(now: now, inboundBytes: lastActivityBytesIn)
        switch keepAlive.tick(now: now, inboundBytes: lastActivityBytesIn) {
        case .none:
            break
        case .probe(let value):
            doOutput(.zero, chunkStreamId: .control, message: RTMPUserControlMessage(event: .ping, value: value))
            await logKeepAliveTransport("probe queued", decision: keepAlive.diagnosticDescription(now: now, inboundBytes: lastActivityBytesIn), generation: generation)
        case .declareDead:
            log(.error, "Keepalive pong timeout, forcing reconnect",
                detail: "value=\(keepAlive.value) timeout=\(keepAlivePongTimeout)s \(beforeTick)",
                always: true)
            await logKeepAliveTransport("timeout", decision: beforeTick, generation: generation)
            guard generation == connectGeneration, state == .connected else { return }
            await socket?.close()
        case .disablePongDetection:
            log(.warn, "Server does not answer keepalive pings; disabling pong-based death detection",
                detail: "unanswered=\(keepAlive.unansweredProbes)",
                always: true)
        }
    }

    /// 低頻心跳傳輸快照；socket 完成量不等於 ping 完成或伺服器確認。
    /// - Parameters:
    ///   - event: 探測入列或逾時事件。
    ///   - decision: 決策當下的接收計數與等待時間。
    ///   - generation: 決策所屬連線，避免 await 後混入新連線資料。
    private func logKeepAliveTransport(_ event: String, decision: String, generation: Int) async {
        let idle = lastInboundActivityUptime.map { String(format: "%.3f", ProcessInfo.processInfo.systemUptime - $0) } ?? "unknown"
        let transport = await socket?.transportDiagnostics()
        guard generation == connectGeneration else { return }
        let detail: String
        if let transport {
            detail = "socketGeneration=\(transport.generation) queuedBytes=\(transport.queuedBytes) completedBytes=\(transport.completedBytes) failedBatchBytes=\(transport.failedBatchBytes) completedBatches=\(transport.completedBatches) failedBatches=\(transport.failedBatches)"
        } else {
            detail = "transport=unavailable"
        }
        log(.info, "Keepalive diagnostic: \(event)", detail: "generation=\(generation) \(decision) inboundIdleSeconds=\(idle) \(detail)", always: true)
    }

    /// 為目前握手階段武裝逾時。每次狀態前進都以遞增 token 使前一階段的計時器
    /// 失效，避免它誤殺已前進的連線。
    private func armStageTimeout(generation: Int, stage: String, seconds: Int) {
        connectStageToken += 1
        let token = connectStageToken
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            await self?.stageTimeoutIfPending(generation: generation, token: token, stage: stage, seconds: seconds)
        }
    }

    /// Fails a connect whose handshake stage did not complete within its deadline.
    /// `generation` guards against a stale timer from a previous attempt, and
    /// `token` against a timer from an earlier stage of the same attempt.
    private func stageTimeoutIfPending(generation: Int, token: Int, stage: String, seconds: Int) async {
        guard generation == connectGeneration,
              token == connectStageToken,
              let operation = operations.removeValue(forKey: Self.connectTransactionId) else {
            return
        }
        log(.error, "Connect timed out", detail: "stage=\(stage) timeout=\(seconds)s generation=\(generation)", always: true)
        logConnectDiagnostic("timeout", detail: "stage=\(stage) state=\(state) postHandshakeBytes=\(connectReceivedBytes) messages=\(connectParsedMessages) bufferedBytes=\(inputBuffer.remaining) chunkSize=\(chunkSizeC) pendingTransactions=\(operations.keys.sorted())", force: true)
        for (csid, header) in chunks.sorted(by: { $0.key < $1.key }).prefix(16) {
            logConnectDiagnostic("pending chunk", detail: "csid=\(csid) type=\(header.messageTypeId) stream=\(header.messageStreamId) received=\(header.receivedPayloadBytes) expected=\(header.messageLength)", force: true)
        }
        try? await closeTransport(reason: "stageTimeout")
        operation.resume(throwing: Error.requestTimedOut)
    }

    private func handleReceiveLoss(_ reason: String) async {
        let epoch = stopGeneration
        let resume = connected && initialConnect == nil && isReconnectEnabled
        try? await closeTransport(reason: reason)
        guard resume, epoch == stopGeneration, isReconnectEnabled, !isReconnecting,
              reconnectionTask == nil, state == .disconnected else { return }
        reconnectionTask = Task { await self.startReconnection() }
    }

    private func startReconnection() async {
        guard !isReconnecting else {
            return
        }
        isReconnecting = true
        defer {
            isReconnecting = false
            reconnectionTask = nil
        }
        while isReconnectEnabled && reconnectAttempts < maxReconnectAttempts {
            guard !Task.isCancelled else {
                return
            }
            reconnectAttempts += 1
            let delay = min(reconnectBaseDelay << (reconnectAttempts - 1), reconnectMaxDelay)
            log(.info, "Reconnecting in \(delay)s", detail: "attempt \(reconnectAttempts)/\(maxReconnectAttempts)", always: true)
            await onReconnectStateChanged?(.started(attempt: reconnectAttempts, maxAttempts: maxReconnectAttempts))
            do {
                try await Task.sleep(nanoseconds: delay * 1_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, isReconnectEnabled else {
                return
            }
            do {
                _ = try await performConnect(command, arguments: arguments)
                try Task.checkCancellation()
                for stream in streams {
                    try Task.checkCancellation()
                    await stream.dispatch(.reset)
                    try Task.checkCancellation()
                    try await stream.createStream()
                    try Task.checkCancellation()
                    try await stream.resumePublishing()
                }
                guard !Task.isCancelled, isReconnectEnabled else { return }
                guard connected else { throw Error.socketErrorOccurred(nil) }
                log(.info, "Reconnect succeeded", detail: "attempt \(reconnectAttempts)/\(maxReconnectAttempts)", always: true)
                scheduleReconnectBudgetReset()
                await onReconnectStateChanged?(.succeeded)
                // 通知消費端期間可能再次斷線，此時接收迴圈不會另建重連工作。
                if state == .disconnected { continue }
                return
            } catch {
                guard !Task.isCancelled, isReconnectEnabled else { return }
                log(.warn, "Reconnect attempt failed", detail: "attempt \(reconnectAttempts)/\(maxReconnectAttempts) error=\(error)", always: true)
                await onReconnectStateChanged?(.failed(error))
                if case Error.requestFailed = error { break }
                if case RTMPStream.Error.requestFailed = error { break }
                // createStream 或續播失敗時 TCP 仍可能存活。先結束舊世代再重試。
                if connected && !Task.isCancelled {
                    try? await closeTransport(reason: "resumeFailed")
                }
            }
        }
        guard !Task.isCancelled, isReconnectEnabled else { return }
        log(.error, "Reconnect exhausted", detail: "attempts=\(reconnectAttempts)/\(maxReconnectAttempts)", always: true)
        await onReconnectStateChanged?(.exhausted)
    }

    /// 成功重連後開始觀察穩定期間；舊世代或已關閉的連線不可清除新額度。
    private func scheduleReconnectBudgetReset() {
        reconnectBudgetTask?.cancel()
        let generation = connectGeneration
        reconnectBudgetTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 60_000_000_000) }
            catch { return }
            await self?.resetReconnectBudget(generation: generation)
        }
    }

    /// 僅對仍持續連線的同一世代恢復額度，短時間反覆斷線仍受五次上限保護。
    private func resetReconnectBudget(generation: Int) {
        guard generation == connectGeneration, connected, !isClosing else { return }
        reconnectAttempts = 0
        reconnectBudgetTask = nil
        log(.info, "Reconnect budget reset", detail: "generation=\(generation) connectedSeconds=60", always: true)
    }

    /// Closes the connection from the server.
    /// `NetworkConnection` 協定要求的無參數入口；關閉原因固定標為 `external`。
    public func close() async throws {
        try await close(reason: "external")
    }

    /// 關閉連線。`reason` 會寫進日誌，用來分辨是誰要求關閉：
    /// `external`＝呼叫端主動、`serverClose`＝伺服器送 close 命令、
    /// `stageTimeout`／`recvLoop*`／`protocolError*`＝內部偵測到問題。
    public func close(reason: String) async throws {
        // 即使暫時沒有 socket，外部停止也必須取消退避中的任務。
        stopGeneration &+= 1
        initialConnect?.cancel()
        reconnectionTask?.cancel()
        try await closeTransport(reason: reason)
    }

    private func closeTransport(reason: String) async throws {
        guard !isClosing, state != .disconnected else { return }
        isClosing = true
        defer { isClosing = false }
        reconnectBudgetTask?.cancel()
        reconnectBudgetTask = nil
        guard state != .uninitialized else {
            throw Error.invalidState
        }

        unregisterLoggerForwarding()
        log(.info, "Close requested, state=\(state) reason=\(reason)", always: true)
        stopKeepAlive()
        uri = nil
        for stream in streams {
            // publishing 一律用 deleteStream（保留 lastPublishName 供重連 resumePublishing）。
            // stream.close() 會清掉 lastPublishName，導致重連後無法自動 republish。
            // 傳遞 socket 的 recv error，讓 stream 拋出 connectionLost(底層錯誤) 而非 .invalidState。
            switch await stream.readyState {
            case .publishing:
                await stream.deleteStream(underlyingError: socket?.lastRecvError)
            default:
                _ = try? await stream.close()
            }
        }
        log(.info, "Close step: streams closed", always: true)
        // 作廢輸出 epoch：finish 佇列，讓 consumer 的 for-await 迴圈能排空後退出。
        outputQueue.invalidate()
        // 等待 output consumer 把緩衝資料（FCUnpublish / deleteStream / 尾幀）
        // 全部送進 socket send queue，再 drain + close。若不 await，consumer 可能
        // 在 socket 關閉後才 flush → 最終訊息/尾幀被丟掉。
        await outputConsumerTask?.value
        log(.info, "Close step: output consumer drained", always: true)
        await socket?.drain()
        log(.info, "Close step: socket drained", always: true)
        await socket?.close()
        log(.info, "Close step: socket closed", always: true)
        await networkMonitor?.stopRunning()
        log(.info, "Close step: network monitor stopped", always: true)

        // 先記下狀態與底層錯誤：state 會在下面被改掉，recv error 則用來分辨
        // 「伺服器拒絕 / 正常關閉」與「連線在握手/connect 途中被底層中斷」。
        let wasConnected = state == .connected
        let recvError = await socket?.lastRecvError
        let didEndStream = await socket?.didEndStream ?? false
        let status = wasConnected ?
            Code.connectClosed.status("") :
            Code.connectFailed.status("")

        state = .disconnected

        for (_, operation) in operations {
            if !wasConnected, let recvError {
                // 帶出真正的底層原因（ECONNRESET…），不要合成空白的
                // Connect.Failed，否則現場無法診斷（曾讓 S2 後資料遺失難查）。
                operation.resume(throwing: Error.socketErrorOccurred(recvError))
            } else if !wasConnected, didEndStream {
                // 乾淨 EOF：伺服器在 connect/publish 完成前關閉連線。用明確的
                // endOfStream 取代空白的 Connect.Failed。
                operation.resume(throwing: Error.socketErrorOccurred(RTMPSocket.Error.endOfStream))
            } else {
                operation.resume(throwing: Error.requestFailed(response: .init(status: status)))
            }
        }
        operations.removeAll()
        // 使任何仍在等待的階段逾時計時器失效，避免關閉後才回報逾時。
        connectStageToken += 1
        statusContinuation?.yield(status)
    }

    @discardableResult
    func doOutput(_ type: RTMPChunkType, chunkStreamId: RTMPChunkStreamId, message: some RTMPMessage, expectedGeneration: UInt64? = nil) -> Int {
        // stream 媒體會帶 expectedGeneration：要求「目前連線已連上」且「世代相符」。
        // 不符（例如呼叫端是舊 epoch 的 stale consumer）就靜默丟棄，避免舊訊息
        // 灌進新 socket。連線自己的控制訊息不帶此參數。
        if let expectedGeneration {
            guard connected, expectedGeneration == outputGeneration else { return 0 }
        }
        if logger.isEnabledFor(level: .trace) {
            logger.trace("<<", message)
        }
        // connect 指令在 connected 變 true 之前也會走這條路（handshake 期間），
        // 所以不能 guard connected；佇列關閉（未啟動 / 已作廢）才是真正的異常。
        guard outputQueue.isOpen else {
            if connected {
                log(.warn, "doOutput dropped: output queue closed (\(chunkStreamId))", always: true)
            }
            return 0
        }
        let data = outputBuffer.putMessage(type, chunkStreamId: chunkStreamId.rawValue, message: message)
        // 入列失敗（佇列滿 / 世代不符 / consumer 已終止）代表有訊息遺失。
        // RTMP 後續封包可能依賴前一則（type-1 header 依賴 type-0、P 幀依賴參考幀），
        // 因此不能只丟這一則，必須作廢整個 epoch 並關閉 transport。
        let kind = firstMediaKind(message)
        guard outputQueue.enqueue((data, kind), expectedGeneration: expectedGeneration) else {
            invalidateOutput(expectedGeneration: outputGeneration, reason: "connection output lost message (\(chunkStreamId))")
            return 0
        }
        return message.payload.count
    }

    /// 已編碼訊息遺失。若繼續送，後續會是沒有前導的依賴幀或 type-1 header。
    /// 關掉當下這個 transport；既有的 recv loop 重連路徑會重建一個乾淨的解碼點。
    /// 以 expectedGeneration 把關，確保 stale 的恢復流程不會誤關新連線。
    func invalidateOutput(expectedGeneration: UInt64, reason: String) {
        guard expectedGeneration == outputGeneration else { return }
        log(.error, "Output continuity lost; closing transport", detail: reason, always: true)
        outputQueue.invalidate()
        outputConsumerTask?.cancel()
        let failedSocket = socket
        Task { await failedSocket?.close() }
    }

    func addStream(_ stream: RTMPStream) {
        guard !streams.contains(where: { $0 === stream }) else { return }
        stream.backpressureSignal = backpressureSignal
        // Push the current video settings so the OOM guard is scaled even if
        // setVideoSettings was called before the stream was wired to the socket.
        backpressureSignal.updateVideoSettings(
            bitRate: stream.outgoing.videoSettings.bitRate,
            maxKeyFrameInterval: stream.outgoing.videoSettings.maxKeyFrameIntervalDuration
        )
        streams.append(stream)
    }

    private var outputBacklogBytes = 0
    private let outputBacklogLock = NSLock()
    /// The task draining `outputQueue` into the socket. `close()` awaits it
    /// so the final buffered messages (FCUnpublish / deleteStream / trailing media
    /// frames) reach the socket's send queue before `drain()` + `close()` — otherwise
    /// the consumer may flush after the socket is torn down and the data is dropped
    /// ("stop 時少送完" / 訊號沒傳遞下去)。
    private var outputConsumerTask: Task<Void, Never>?

    /// 啟動 output consumer：把 outputQueue 的 Data 依序送進指定 socket。
    /// 舊 task 先 cancel，再開新的 epoch；`outputBacklogBytes` 記錄已入列但尚未
    /// 寫入 socket 的位元組數（供 congestion 判斷）。
    private func startOutputConsumer(_ socket: RTMPSocket) {
        outputConsumerTask?.cancel()
        taggedAudio = false
        taggedVideo = false
        let stream = outputQueue.start()
        outputConsumerTask = Task {
            for await (data, kind) in stream {
                guard !Task.isCancelled else { break }
                outputBacklogLock.withLock { outputBacklogBytes += data.count }
                await socket.send(data, firstMedia: kind)
                outputBacklogLock.withLock { outputBacklogBytes -= data.count }
            }
        }
    }

    /// 驅動握手狀態機，並把 RTMP 資料餵進 chunk parser。
    ///
    /// 以迴圈（而非遞迴 `listen(.init())`）在同一次呼叫內完成多個狀態轉換，
    /// 並在握手完成時把 S2 之後的位元組交給 `handleChunks`，避免同段資料遺失。
    private func listen(_ data: Data) async throws {
        var pending = data
        while true {
            switch state {
            case .versionSent:
                handshake.put(pending)
                pending = .init()
                guard handshake.hasS0S1Packet else {
                    return
                }
                guard handshake.s0Version >= 3 else {
                    try await closeTransport(reason: "protocolError.s0")
                    log(.error, "S0 version mismatch", detail: "got \(handshake.s0Version)", always: true)
                    throw Error.requestFailed(response: .init(status: .init(code: Code.connectFailed.rawValue, level: "error", description: "Unsupported RTMP protocol version: \(handshake.s0Version)")))
                }
                log(.debug, "S0S1 received, sending C2", always: true)
                await socket?.send(handshake.c2packet())
                state = .ackSent
                armStageTimeout(generation: connectGeneration, stage: "waiting S2", seconds: handshakeTimeout)
            case .ackSent:
                handshake.put(pending)
                pending = .init()
                guard handshake.hasS2Packet else {
                    return
                }
                state = .handshakeDone
                guard let message = makeConnectionMessage() else {
                    try await closeTransport(reason: "protocolError.connectMessage")
                    return
                }
                await networkMonitor?.startRunning()
                let accepted = doOutput(.zero, chunkStreamId: .command, message: message)
                logConnectDiagnostic("command queued", detail: "txn=\(message.transactionId) payloadBytes=\(message.payload.count) acceptedBytes=\(accepted) outputGeneration=\(outputGeneration)")
                armStageTimeout(generation: connectGeneration, stage: "waiting connect response", seconds: timeout)
                // S2 之後的位元組（伺服器控制訊息 / connect 回應）常與 S2 同段
                // 抵達；必須交給 chunk parser，否則會靜默丟棄、connect 永不 resolve。
                pending = handshake.takeTrailing()
                logConnectDiagnostic("S2 trailing", detail: "bytes=\(pending.count)")
                guard !pending.isEmpty else {
                    return
                }
            case .handshakeDone, .connected:
                try await handleChunks(pending)
                return
            default:
                return
            }
        }
    }

    /// 把收到的位元組餵進 RTMP chunk parser，並派送完整訊息。
    private func handleChunks(_ data: Data) async throws {
        connectReceivedBytes += data.count
        logConnectDiagnostic("receive", detail: "bytes=\(data.count) bufferedBefore=\(inputBuffer.remaining) chunkSize=\(chunkSizeC)")
        inputBuffer.put(data)
        log(.trace, "Input data", detail: "size=\(data.count) buffer=\(inputBuffer.remaining)")
        var rollbackPosition = inputBuffer.position
        do {
            while inputBuffer.hasRemaining {
                rollbackPosition = inputBuffer.position
                let (chunkType, chunkStreamId) = try inputBuffer.getBasicHeader()
                log(.trace, "Chunk header", detail: "type=\(chunkType.rawValue) streamId=\(chunkStreamId)")
                if chunks[chunkStreamId] == nil {
                    chunks[chunkStreamId] = RTMPChunkMessageHeader()
                }
                if let messageHeader = chunks[chunkStreamId] {
                    try inputBuffer.getMessageHeader(chunkType, messageHeader: messageHeader)
                    logConnectDiagnostic("chunk", detail: "fmt=\(chunkType.rawValue) csid=\(chunkStreamId) type=\(messageHeader.messageTypeId) stream=\(messageHeader.messageStreamId) received=\(messageHeader.receivedPayloadBytes) expected=\(messageHeader.messageLength)")
                    if messageHeader.messageTypeId == 1, messageHeader.receivedPayloadBytes == messageHeader.messageLength {
                        guard messageHeader.messageLength == 4 else {
                            log(.error, "Invalid Set Chunk Size length", detail: "bytes=\(messageHeader.messageLength)", always: true)
                            try await closeTransport(reason: "protocolError.chunkSizeLength")
                            return
                        }
                        let wire = messageHeader.payload.map { String(format: "%02X", $0) }.joined()
                        logConnectDiagnostic("chunk size wire", detail: "wire=\(wire)")
                    }
                    if let message = messageHeader.makeMessage() {
                        connectParsedMessages += 1
                        logConnectDiagnostic("message", detail: "type=\(message.type.rawValue) stream=\(message.streamId) bytes=\(message.payload.count)")
                        log(.trace, "Message dispatched", detail: "type=\(message.type.rawValue) streamId=\(message.streamId)")
                        await dispatch(message, type: chunkType)
                        guard state == .handshakeDone || state == .connected else { return }
                        messageHeader.reset()
                    } else if messageHeader.receivedPayloadBytes == messageHeader.messageLength {
                        logConnectDiagnostic("message decode failed or unsupported", detail: "csid=\(chunkStreamId) type=\(messageHeader.messageTypeId) bytes=\(messageHeader.messageLength) amf=\(messageHeader.commandDecodeDiagnostic ?? "unavailable")")
                    }
                }
            }
        } catch RTMPChunkError.unknowChunkType(let value) {
            logger.error("Received unknow chunk type =", value)
            log(.error, "Unknown chunk type", detail: "\(value)")
            try await closeTransport(reason: "protocolError.chunkType")
        } catch RTMPChunkError.bufferUnderflow {
            log(.trace, "Buffer underflow, waiting for more data", detail: "position=\(rollbackPosition) remaining=\(inputBuffer.remaining)")
            inputBuffer.position = rollbackPosition
            logConnectDiagnostic("underflow", detail: "bufferedBytes=\(inputBuffer.remaining) chunkSize=\(chunkSizeC)")
        }
    }

    private func dispatch(_ event: NetworkMonitorEvent) {
        switch event {
        case .status(let report), .publishInsufficientBWOccured(let report):
            if windowSizeS * (sequence + 1) <= report.totalBytesIn {
                doOutput(sequence == 0 ? .zero : .one, chunkStreamId: .control, message: RTMPAcknowledgementMessage(sequence: UInt32(report.totalBytesIn)))
                sequence += 1
            }
            checkLiveness(report)
        case .reset:
            // Fresh connection after reconnect: clear the liveness state so a
            // brand-new socket isn't flagged for a stall inherited from the
            // previous (stale) counters.
            silentIntervals = 0
            lastInboundActivityUptime = nil
            lastActivityBytesIn = 0
            lastActivityBytesOut = 0
            hasSeenActivity = false
            break
        }
        for stream in streams {
            Task { await stream.dispatch(event) }
        }
    }

    /// Detects a silently dead link (half-open TCP / radio drop) that never
    /// errors NWConnection: the recv loop would block forever and no reconnect
    /// would fire. When totalBytesIn and totalBytesOut are both frozen for
    /// `silentIntervalsThreshold` consecutive 1s monitor intervals on a link
    /// that previously carried traffic, force the socket closed — the recv
    /// loop exits, and the existing disconnect/reconnect path in
    /// `performConnect` takes over.
    ///
    /// A frozen byte count is only evidence of a dead link when the socket is
    /// actually failing to push data: an idle source (VFR screen with no
    /// changes and no continuously-sending audio track) legitimately produces
    /// zero bytes out, and killing it would disconnect a healthy link. So the
    /// watchdog only counts an interval when the send queue is non-empty — the
    /// real half-open signature (data queued, nothing draining, nothing in).
    private func checkLiveness(_ report: NetworkMonitorReport) {
        if report.totalBytesIn > lastActivityBytesIn {
            lastInboundActivityUptime = ProcessInfo.processInfo.systemUptime
        }
        let moved = report.totalBytesIn != lastActivityBytesIn || report.totalBytesOut != lastActivityBytesOut
        lastActivityBytesIn = report.totalBytesIn
        lastActivityBytesOut = report.totalBytesOut
        if moved {
            hasSeenActivity = true
            silentIntervals = 0
            return
        }
        guard state == .connected, hasSeenActivity else {
            silentIntervals = 0
            return
        }
        // No pending output → the source is idle, not the link. Skip.
        guard 0 < backpressureSignal.queueBytesCurrent else {
            silentIntervals = 0
            return
        }
        silentIntervals += 1
        guard Self.silentIntervalsThreshold <= silentIntervals else {
            return
        }
        log(.warn, "Liveness watchdog: no traffic for \(silentIntervals)s, forcing socket close", detail: "in=\(report.totalBytesIn) out=\(report.totalBytesOut)", always: true)
        silentIntervals = 0
        hasSeenActivity = false
        Task {
            // Only force-close when a stream is actively publishing. A
            // connection that is intentionally idle (connected but no stream,
            // or paused playback) must not be killed for being quiet.
            for stream in streams {
                if await stream.readyState == .publishing {
                    await self.socket?.close()
                    return
                }
            }
        }
    }

    private func dispatch(_ message: some RTMPMessage, type: RTMPChunkType) async {
        if logger.isEnabledFor(level: .trace) {
            logger.trace(">>", message)
        }
        if message.streamId == 0 {
            switch message {
            case let message as RTMPSetChunkSizeMessage:
                guard message.size > 0, message.size <= UInt32(RTMPChunkBuffer.defaultMaxBufferSize) else {
                    // 不可悄悄更改對端分塊規則，否則後續 continuation header 會被當成 payload。
                    log(.error, "Unsupported Set Chunk Size", detail: "announced=\(message.size) supportedMax=\(RTMPChunkBuffer.defaultMaxBufferSize)", always: true)
                    try? await closeTransport(reason: "protocolError.chunkSize")
                    return
                }
                chunkSizeC = Int(message.size)
                logConnectDiagnostic("chunk size", detail: "announced=\(message.size) effective=\(chunkSizeC)")
            case let message as RTMPWindowAcknowledgementSizeMessage:
                windowSizeC = Int64(message.size)
            case let message as RTMPSetPeerBandwidthMessage:
                bandWidth = message.size
            case let message as RTMPCommandMessage:
                // 僅記錄已知協定命令名稱；未知字串可能含伺服器回送的敏感資料。
                let safeCommand = ["_result", "_error", "onStatus", "close"].contains(message.commandName) ? message.commandName : "other"
                logConnectDiagnostic("command decoded", detail: "command=\(safeCommand) txn=\(message.transactionId) responder=\(operations[message.transactionId] != nil) arguments=\(message.arguments.count)")
                let response = RTMPResponse(message)
                defer {
                    if let status = response.status {
                        statusContinuation?.yield(status)
                    }
                }
                guard let responder = operations.removeValue(forKey: message.transactionId) else {
                    log(.trace, "No responder", detail: "cmd=\(message.commandName) txn=\(message.transactionId)")
                    switch message.commandName {
                    case "close":
                        try? await closeTransport(reason: "serverClose")
                    default:
                        break
                    }
                    return
                }
                log(.info, "Response: \(message.commandName)", detail: "txn=\(message.transactionId)", always: true)
                switch message.commandName {
                case "_result":
                    if message.transactionId == Self.connectTransactionId {
                        log(.info, "Connect success", always: true)
                        state = .connected
                        chunkSizeS = chunkSize
                        doOutput(.zero, chunkStreamId: .control, message: RTMPSetChunkSizeMessage(size: UInt32(chunkSizeS)))
                        if let info = response.arguments.first as? AMFObject,
                           let rawMap = info["videoFourCcInfoMap"],
                           let serverMap = rawMap as? AMFObject {
                            serverSupportedVideoCodecs = Set(serverMap.compactMap { key, value in
                                let flags: Int
                                if let intVal = value as? Int {
                                    flags = intVal
                                } else if let doubleVal = value as? Double {
                                    flags = Int(doubleVal)
                                } else {
                                    return nil
                                }
                                guard flags & 0x02 != 0 else { return nil }
                                return key
                            })
                            log(.debug, "Server supports video codecs: \(serverSupportedVideoCodecs)")
                            let hevcFlags: Int
                            if let intVal = videoFourCcInfoMap?["hvc1"] as? Int {
                                hevcFlags = intVal
                            } else if let doubleVal = videoFourCcInfoMap?["hvc1"] as? Double {
                                hevcFlags = Int(doubleVal)
                            } else {
                                hevcFlags = 0
                            }
                            if hevcFlags & 0x02 != 0 && !serverSupportedVideoCodecs.contains("hvc1") {
                                log(.warn, "Server does NOT support HEVC/hvc1, will fallback to H.264")
                            }
                        }
                    }
                    responder.resume(returning: response)
                default:
                    log(.error, "Command error", detail: "\(response)", always: true)
                    responder.resume(throwing: Error.requestFailed(response: response))
                }
            case let message as RTMPSharedObjectMessage:
                guard let remotePath = uri?.absoluteWithoutQueryString else {
                    return
                }
                let persistence = (message.flags[3] & 2) != 0
                await RTMPSharedObject.getRemote(withName: message.sharedObjectName, remotePath: remotePath, persistence: persistence).on(message: message)
            case let message as RTMPUserControlMessage:
                switch message.event {
                case .ping:
                    doOutput(.zero, chunkStreamId: .control, message: RTMPUserControlMessage(event: .pong, value: message.value))
                case .pong:
                    // Positive liveness: the server answered our keepalive ping.
                    keepAlive.onPong()
                default:
                    for stream in streams where await stream.id == message.value {
                        Task { await stream.dispatch(message, type: type) }
                    }
                }
            default:
                break
            }
        } else {
            for stream in streams where await stream.id == message.streamId {
                Task { await stream.dispatch(message, type: type) }
            }
        }
    }

    private func makeConnectionMessage() -> RTMPCommandMessage? {
        guard let uri else {
            return nil
        }
        var app = uri.path.isEmpty ? "" : String(uri.path[uri.path.index(uri.path.startIndex, offsetBy: 1)...])
        if let query = uri.query {
            app += "?" + query
        }
        var commandObject: AMFObject = [
            "app": app,
            "flashVer": flashVer,
            "tcUrl": uri.absoluteWithoutAuthenticationString,
            "fpad": false,
            "capabilities": Self.defaultCapabilities,
            "audioCodecs": SupportSound.aac.rawValue,
            "videoCodecs": SupportVideo.h264.rawValue,
            "videoFunction": VideoFunction.clientSeek.rawValue,
            "pageUrl": pageUrl,
        ]
        commandObject["swfUrl"] = swfUrl
        commandObject["objectEncoding"] = objectEncoding.rawValue
        if 0 < capsEx {
            commandObject["capsEx"] = capsEx
        }
        fourCcList.map { commandObject["fourCcList"] = $0 }
        videoFourCcInfoMap.map { commandObject["videoFourCcInfoMap"] = $0 }
        audioFourCcInfoMap.map { commandObject["audioFourCcInfoMap"] = $0 }
        return RTMPCommandMessage(
            streamId: 0,
            transactionId: Self.connectTransactionId,
            objectEncoding: .amf0,
            commandName: "connect",
            commandObject: commandObject,
            arguments: arguments
        )
    }
}

extension RTMPConnection {
    public var objectEncoding: RTMPObjectEncoding {
        RTMPConnection.defaultObjectEncoding
    }

    public var status: AsyncStream<RTMPStatus> {
        AsyncStream { continuation in
            statusContinuation = continuation
        }
    }

    func log(_ level: RTMPLogLevel, _ message: String, detail: String? = nil, always: Bool = false, file: String = #file, line: Int = #line) {
        guard always || level.severity >= minimumLogLevel.severity else {
            return
        }
        let event = RTMPLogEvent(level: level, message: message, detail: detail, always: always, file: file, line: line)
        onLog?(event)
    }

    /// 註冊 HaishinKit module logger（`HaishinKit.logger`）輸出轉送：所有
    /// framework 內部日誌（AudioMixerTrack 的來源格式、AEC、resync、stall 等）
    /// 流經本 connection 的 `onLog`，app 可不下 Xcode 直接送到伺服器。
    /// 使用 token-based 額外 handler，避免多個 RTMPConnection 互相覆蓋全域
    /// logger handler。level filter 必須在 Task 建立前完成，避免 trace/debug
    /// hot path 只為了稍後被丟棄而產生大量 Task。
    nonisolated private func registerLoggerForwarding(_ minimumLogLevel: RTMPLogLevel) {
        unregisterLoggerForwarding()
        loggerHandlerId = HaishinKit.logger.installLogHandler { [weak self, minimumLogLevel] level, message in
            guard let connection = self else {
                return
            }
            let rtmpLevel = level.rtmpLevel
            guard rtmpLevel.severity >= minimumLogLevel.severity else {
                return
            }
            Task {
                await connection.log(rtmpLevel, message)
            }
        }
    }

    nonisolated private func unregisterLoggerForwarding() {
        guard let loggerHandlerId else {
            return
        }
        HaishinKit.logger.removeLogHandler(id: loggerHandlerId)
        self.loggerHandlerId = nil
    }

    private var chunkSizeC: Int {
        get { inputBuffer.chunkSize }
        set { inputBuffer.chunkSize = newValue }
    }

    private var chunkSizeS: Int {
        get { outputBuffer.chunkSize }
        set { outputBuffer.chunkSize = newValue }
    }
}

extension RTMPConnection.ConnectionState: CustomStringConvertible {
    public var description: String {
        switch self {
        case .uninitialized: return "uninitialized"
        case .connecting: return "connecting"
        case .versionSent: return "versionSent"
        case .ackSent: return "ackSent"
        case .handshakeDone: return "handshakeDone"
        case .connected: return "connected"
        case .disconnected: return "disconnected"
        case .error: return "error"
        }
    }
}
