@preconcurrency import AVFAudio
import AVFoundation
import Combine
import HaishinKit
import VideoToolbox

#if canImport(UIKit)
import UIKit
typealias View = UIView
#endif

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
typealias View = NSView
#endif

private struct RTMPOutputItem: Sendable {
    let type: RTMPChunkType
    let chunkStreamId: RTMPChunkStreamId
    let message: any RTMPMessage
}

/// An object that provides the interface to control a one-way channel over an RTMPConnection.
public actor RTMPStream {
    /// The error domain code.
    public enum Error: Swift.Error {
        /// An invalid internal stare.
        case invalidState
        /// The requested operation timed out.
        case requestTimedOut
        /// A request fails.
        case requestFailed(response: RTMPResponse)
        /// An unsupported codec.
        case unsupportedCodec
        /// Connection was lost unexpectedly; carries the underlying socket/receive error.
        case connectionLost((any Swift.Error)?)
    }

    /// NetStatusEvent#info.code for NetStream
    /// - seealso: https://help.adobe.com/en_US/air/reference/html/flash/events/NetStatusEvent.html#NET_STATUS
    public enum Code: String {
        case bufferEmpty               = "NetStream.Buffer.Empty"
        case bufferFlush               = "NetStream.Buffer.Flush"
        case bufferFull                = "NetStream.Buffer.Full"
        case connectClosed             = "NetStream.Connect.Closed"
        case connectFailed             = "NetStream.Connect.Failed"
        case connectRejected           = "NetStream.Connect.Rejected"
        case connectSuccess            = "NetStream.Connect.Success"
        case drmUpdateNeeded           = "NetStream.DRM.UpdateNeeded"
        case failed                    = "NetStream.Failed"
        case multicastStreamReset      = "NetStream.MulticastStream.Reset"
        case pauseNotify               = "NetStream.Pause.Notify"
        case playFailed                = "NetStream.Play.Failed"
        case playFileStructureInvalid  = "NetStream.Play.FileStructureInvalid"
        case playInsufficientBW        = "NetStream.Play.InsufficientBW"
        case playNoSupportedTrackFound = "NetStream.Play.NoSupportedTrackFound"
        case playReset                 = "NetStream.Play.Reset"
        case playStart                 = "NetStream.Play.Start"
        case playStop                  = "NetStream.Play.Stop"
        case playStreamNotFound        = "NetStream.Play.StreamNotFound"
        case playTransition            = "NetStream.Play.Transition"
        case playUnpublishNotify       = "NetStream.Play.UnpublishNotify"
        case publishBadName            = "NetStream.Publish.BadName"
        case publishIdle               = "NetStream.Publish.Idle"
        case publishStart              = "NetStream.Publish.Start"
        case recordAlreadyExists       = "NetStream.Record.AlreadyExists"
        case recordFailed              = "NetStream.Record.Failed"
        case recordNoAccess            = "NetStream.Record.NoAccess"
        case recordStart               = "NetStream.Record.Start"
        case recordStop                = "NetStream.Record.Stop"
        case recordDiskQuotaExceeded   = "NetStream.Record.DiskQuotaExceeded"
        case secondScreenStart         = "NetStream.SecondScreen.Start"
        case secondScreenStop          = "NetStream.SecondScreen.Stop"
        case seekFailed                = "NetStream.Seek.Failed"
        case seekInvalidTime           = "NetStream.Seek.InvalidTime"
        case seekNotify                = "NetStream.Seek.Notify"
        case stepNotify                = "NetStream.Step.Notify"
        case unpauseNotify             = "NetStream.Unpause.Notify"
        case unpublishSuccess          = "NetStream.Unpublish.Success"
        case videoDimensionChange      = "NetStream.Video.DimensionChange"

        public var level: String {
            switch self {
            case .bufferEmpty:
                return "status"
            case .bufferFlush:
                return "status"
            case .bufferFull:
                return "status"
            case .connectClosed:
                return "status"
            case .connectFailed:
                return "error"
            case .connectRejected:
                return "error"
            case .connectSuccess:
                return "status"
            case .drmUpdateNeeded:
                return "status"
            case .failed:
                return "error"
            case .multicastStreamReset:
                return "status"
            case .pauseNotify:
                return "status"
            case .playFailed:
                return "error"
            case .playFileStructureInvalid:
                return "error"
            case .playInsufficientBW:
                return "warning"
            case .playNoSupportedTrackFound:
                return "status"
            case .playReset:
                return "status"
            case .playStart:
                return "status"
            case .playStop:
                return "status"
            case .playStreamNotFound:
                return "error"
            case .playTransition:
                return "status"
            case .playUnpublishNotify:
                return "status"
            case .publishBadName:
                return "error"
            case .publishIdle:
                return "status"
            case .publishStart:
                return "status"
            case .recordAlreadyExists:
                return "status"
            case .recordFailed:
                return "error"
            case .recordNoAccess:
                return "error"
            case .recordStart:
                return "status"
            case .recordStop:
                return "status"
            case .recordDiskQuotaExceeded:
                return "error"
            case .secondScreenStart:
                return "status"
            case .secondScreenStop:
                return "status"
            case .seekFailed:
                return "error"
            case .seekInvalidTime:
                return "error"
            case .seekNotify:
                return "status"
            case .stepNotify:
                return "status"
            case .unpauseNotify:
                return "status"
            case .unpublishSuccess:
                return "status"
            case .videoDimensionChange:
                return "status"
            }
        }

        func status(_ description: String) -> RTMPStatus {
            return .init(code: rawValue, level: level, description: description)
        }
    }

    /// The type of publish options.
    public enum HowToPublish: String, Sendable {
        /// Publish with server-side recording.
        case record
        /// Publish with server-side recording which is to append file if exists.
        case append
        /// Publish with server-side recording which is to append and ajust time file if exists.
        case appendWithGap
        /// Publish.
        case live
    }

    static let defaultID: UInt32 = 0
    static let supportedAudioCodecs: [AudioCodecSettings.Format] = [.aac, .opus]
    static let supportedVideoCodecs: [VideoCodecSettings.Format] = VideoCodecSettings.Format.allCases

    /// The RTMPStream metadata.
    public private(set) var metadata: AMFArray = .init(count: 0)
    /// The RTMPStreamInfo object whose properties contain data.
    public private(set) var info = RTMPStreamInfo()
    /// The object encoding (AMF). Framework supports AMF0 only.
    public private(set) var objectEncoding = RTMPConnection.defaultObjectEncoding
    /// The boolean value that indicates audio samples allow access or not.
    public private(set) var audioSampleAccess: Bool {
        get { inflowLock.withLock { _audioSampleAccess } }
        set { inflowLock.withLock { _audioSampleAccess = newValue } }
    }
    /// The boolean value that indicates video samples allow access or not.
    public private(set) var videoSampleAccess: Bool {
        get { inflowLock.withLock { _videoSampleAccess } }
        set { inflowLock.withLock { _videoSampleAccess = newValue } }
    }
    /// 直播影片長 gap 的 wire 時間軸上限；nil 表示保留來源 gap，不壓縮。
    /// 只影響 video RTMPTimestamp，不改變 audio 時間軸。
    public var videoGapCompressionLimit: TimeInterval? = 2.0

    /// 更新直播影片 gap 壓縮上限；nil 供 A/B 停用壓縮。
    public func setVideoGapCompressionLimit(_ seconds: TimeInterval?) {
        videoGapCompressionLimit = seconds
    }

    /// The number of video frames per seconds.
    @Published public private(set) var currentFPS: UInt16 = 0
    /// The ready state of stream.
    @Published public private(set) var readyState: StreamReadyState = .idle
    /// The stream of events you receive RTMP status events from a service.
    public var status: AsyncStream<RTMPStatus> {
        AsyncStream { continuation in
            statusContinuation = continuation
        }
    }
    /// The stream's name used for FMLE-compatible sequences.
    public private(set) var fcPublishName: String?

    public private(set) var videoTrackId: UInt8? = UInt8.max
    public private(set) var audioTrackId: UInt8? = UInt8.max

    private var isPaused = false
    private var startedAt = Date() {
        didSet {
            dataTimestamps.removeAll()
        }
    }
    private var pendingPublish: UUID?
    var hasResumeTarget: Bool { lastPublishName != nil }
    var hasPublishResources: Bool {
        pendingPublish != nil || continuation != nil || responseTimeout != nil ||
            outputConsumerTask != nil || outputQueue.isOpen || publishTask != nil
    }
    private var lastPublishName: String?
    private var lastPublishType: HowToPublish = .live
    nonisolated(unsafe) package var outputs: [any StreamOutput] = []
    private var frameCount: UInt16 = 0
    private var videoStallCount: Int = 0
    private var videoSourceStallCount: Int = 0
    private var audioStallCount: Int = 0
    private var warnedNilPacketDuration = false
    // 上一次有效的 packetDuration：`packetDuration` 異常回 nil（sampleRate<=0）時
    // 用它當 fallback，讓 wire 永不退回 source-time cadence（斷續音來源）。
    private var lastAudioPacketDuration: TimeInterval?
    private let inflowLock = NSLock()
    /// Congestion signal owned by RTMPConnection. Read from the nonisolated
    /// mixer path to drop raw frames *before* encoding when the network can't
    /// keep up (dropping encoded RTMP messages would break the GOP / A/V sync).
    nonisolated(unsafe) weak var backpressureSignal: SocketBackpressure?
    private nonisolated(unsafe) var _videoInputFrames: Int = 0
    private nonisolated(unsafe) var _audioInputFrames: Int = 0
    private nonisolated(unsafe) var _audioSampleAccess = true
    private nonisolated(unsafe) var _videoSampleAccess = true

    private var videoInputFrames: Int {
        get { inflowLock.withLock { _videoInputFrames } }
        set { inflowLock.withLock { _videoInputFrames = newValue } }
    }
    /// PTS（秒）of the latest raw video frame received. The authoritative
    /// liveness signal: for variable-frame-rate sources (ReplyKIT screen
    /// capture) frame COUNT legitimately drops when the picture is static,
    /// but the PTS of every delivered frame still advances — a stalled
    /// pipeline is one whose input PTS no longer moves, not one that sends
    /// few frames.
    private nonisolated(unsafe) var _lastVideoInputPTSSeconds: Double = -1
    private var lastVideoInputPTSSeconds: Double {
        get { inflowLock.withLock { _lastVideoInputPTSSeconds } }
        set { inflowLock.withLock { _lastVideoInputPTSSeconds = newValue } }
    }
    /// PTS snapshot from the previous status interval (for PTS-advance checks).
    private var lastStatusVideoInputPTSSeconds: Double = -1
    /// Wire-cumulative PTS (seconds) of the last encoded frame sent, snapshotted
    /// at the previous status interval.
    private var lastStatusVideoOutputPTSSeconds: Double = -1
    private var lastStatusAudioOutputPTSSeconds: Double = -1
    private var videoOutputPTSRegressions = 0
    private var audioOutputPTSRegressions = 0
    private var audioInputFrames: Int {
        get { inflowLock.withLock { _audioInputFrames } }
        set { inflowLock.withLock { _audioInputFrames = newValue } }
    }
    private var audioSentFrames: Int = 0
    private var audioSentBytes: Int = 0
    private var videoSentBytes: Int = 0
    private var hasSentVideoFrame = false
    private var hasSentMetadata = false
    private var metadataIncludesVideo = false
    private var lastStatusTime = Date.distantPast
    // `publish throughput` log 節流：NetworkMonitor 每 1s 發 .status，改為每 30
    // 個 status（≈30s）才印一筆，避免每秒 log 增加發熱/CPU 與伺服器流量。
    private var publishThroughputLogCount = 0
    // Public recovery calls may be driven by noisy app lifecycle/socket events.
    // Keep the cooldown at the public edge so internal stall recovery can still
    // retry based on real pipeline health.
    private static let externalEncodingRestartCooldown: TimeInterval = 3
    private var lastExternalVideoEncodingRestartAt: Date = .distantPast
    private var lastExternalAudioEncodingRestartAt: Date = .distantPast
    // 最新影音輸出不是配對樣本，只用於觀測，不能據此改寫內容時間。
    private var audioBuffer: AVAudioCompressedBuffer?
    private var howToPublish: RTMPStream.HowToPublish = .live
    private var responseTimeout: Task<Void, Never>?
    private var continuation: CheckedContinuation<RTMPResponse, any Swift.Error>? {
        didSet {
            // 舊 publish 的逾時不可結束重連後的新請求。
            responseTimeout?.cancel()
            guard continuation != nil else {
                responseTimeout = nil
                expectedResponse = nil
                return
            }
            let delay = requestTimeout * 1_000_000
            responseTimeout = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: delay) } catch { return }
                await self?.expirePendingResponse()
            }
        }
    }
    private func expirePendingResponse() {
        guard !Task.isCancelled else { return }
        continuation?.resume(throwing: Error.requestTimedOut)
        continuation = nil
    }
    private var dataTimestamps: [String: Date] = .init()
    private var audioTimestamp: RTMPTimestamp<AVAudioTime> = .init()
    private var videoTimestamp: RTMPTimestamp<CMTime> = .init()
    private var requestTimeout = RTMPConnection.defaultRequestTimeout
    private var expectedResponse: Code?
    package var bitRateStrategy: (any StreamBitRateStrategy)?
    private var statusContinuation: AsyncStream<RTMPStatus>.Continuation?
    /// stream 層的輸出佇列（RTMPOutputItem：尚未序列化的 chunk + message）。
    /// 與連線層的 outputQueue<Data> 是兩段管線：此處先保序，再由 consumer
    /// 逐筆 hop 到 connection 序列化送出。
    private var outputQueue = RTMPOutputQueue<RTMPOutputItem>()
    private var publishTask: Task<Void, Never>?
    /// publish 管線的世代。startOutgoing / stopPublishTasks 各 +1，讓舊的
    /// task group（即使 cancellation 尚未生效）無法再 append / encode 新資料。
    nonisolated private let videoOutputDiagnostics = VideoPipelineEventTracker()
    private(set) var publishGeneration: UInt64 = 0
    private var auditedVideoGeneration: UInt64?

    private func auditFirstEncodedVideo(_ sample: CMSampleBuffer, format: CMFormatDescription) {
        let codec = CMFormatDescriptionGetMediaSubType(format)
        let hevc = codec == kCMVideoCodecType_HEVC
        var sets = Set<Int>()
        var count = 0
        var length: Int32 = 0
        var status: OSStatus = 0
        if hevc || codec == kCMVideoCodecType_H264 {
            let read = hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
            for index in 0..<64 {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                status = read(format, index, &pointer, &size, &count, &length)
                guard status == noErr, let pointer, size > (hevc ? 2 : 1) else { break }
                sets.insert(hevc ? Int((pointer[0] >> 1) & 63) : Int(pointer[0] & 31))
                if index + 1 >= count { break }
            }
        }
        let generation = publishGeneration
        let detail = "generation=\(generation) codecHex=\(String(codec, radix: 16)) bytes=\(CMSampleBufferGetTotalSampleSize(sample))" +
            " pts=\(sample.presentationTimeStamp.seconds) keyFrame=\(!sample.isNotSync) ready=\(CMSampleBufferDataIsReady(sample))" +
            " parameterSets=\(count) nalLengthBytes=\(length) parameterStatus=\(status)" +
            " vps=\(hevc && sets.contains(32)) sps=\(sets.contains(hevc ? 33 : 7)) pps=\(sets.contains(hevc ? 34 : 8))"
        Task { await connection?.log(.info, "First encoded video", detail: detail, always: true) }
    }
    // 與 actor 的發布世代一起重設，永不持有壓縮媒體樣本。
    private var encodingTracker = RTMPEncodingTracker()
    private var lastVideoDiagnosticSnapshot: VideoPipelineSnapshot?
    private var outputGeneration: UInt64 { outputQueue.generation }
    /// 啟動 output consumer 時記下的「連線輸出世代」。送出時帶回 connection 比對，
    /// 重連後世代不符即拒收，避免 stale consumer 灌錯連線。
    private var connectionOutputGeneration: UInt64?
    private var outputConsumerTask: Task<Void, Never>?
    /// true = 尚未送出（或已失去）可解碼的 keyframe；在拿到下一顆 keyframe 前
    /// 不送任何 P 幀，避免下游以殘缺 GOP 起解。
    private var waitingForVideoKeyFrame = true
    nonisolated private let mixerOutputBridge = MediaMixerOutputBridge()
    private(set) var id: UInt32 = RTMPStream.defaultID
    package lazy var incoming = IncomingStream(self)
    nonisolated package let outgoing = OutgoingStream()
    private weak var connection: RTMPConnection?

    private var audioHeaders = AudioSequenceHeaderGate<AVAudioFormat>()
    private var firstAudioQueued = false
    private var firstVideoQueued = false
    private var firstVideoHeaderQueued = false

    /// Playback uses audioFormat. Publishing commits a format only after its header is queued.
    private func prepareAudioHeader(_ format: AVAudioFormat) -> Bool {
        let result = audioHeaders.prepare(format) { first in
            // Type 0 uses the cumulative wire time. Type 1 adds no time on a format change.
            let timestamp = first ? UInt32(audioTimestamp.cumulativeTime * 1000) : 0
            return RTMPAudioMessage(streamId: id, timestamp: timestamp, formatDescription: format.formatDescription)
        } enqueue: { message, first in
            doOutput(first ? .zero : .one, chunkStreamId: .audio, message: message)
        }
        switch result {
        case .unchanged:
            return true
        case let .queued(first, retries):
            logStartup("AudioHeaderQueued", "first=\(first) retries=\(retries) rate=\(format.sampleRate) channels=\(format.channelCount)")
            return true
        case let .failed(build, attempts):
            if attempts == 1 || attempts.isMultiple(of: 256) {
                let stage = build ? "build" : "enqueue"
                logStartup("AudioHeaderFailed", "stage=\(stage) attempts=\(attempts) rate=\(format.sampleRate) channels=\(format.channelCount)", warning: true)
            }
            return false
        }
    }

    private var audioFormat: AVAudioFormat? {
        didSet {
            guard audioFormat != oldValue else {
                return
            }
            switch readyState {
            case .playing:
                if let audioFormat {
                    audioBuffer = AVAudioCompressedBuffer(format: audioFormat, packetCapacity: 1, maximumPacketSize: 1024 * Int(audioFormat.channelCount))
                } else {
                    audioBuffer = nil
                }
            default:
                break
            }
        }
    }

    private var videoFormat: CMFormatDescription? {
        didSet {
            // 只在 publishing 且有變化時送 sequence header。第一次（oldValue == nil）
            // 用 type-0，其餘（格式變更 / 週期性重送）用 type-1。
            guard let videoFormat, videoFormat != oldValue, readyState == .publishing else { return }
            sendVideoSequenceHeader(videoFormat, first: oldValue == nil)
        }
    }

    /// 送出 video sequence header（SPS/PPS）。
    /// `first` 決定 type-0 / type-1 與時間戳規則：type-0 要帶「真實 wire 累積位置」
    /// （videoTimestamp.cumulativeTime），type-1 則是 0 delta。重送時不可再用
    /// 絕對時間戳，否則會在每個週期性 keyframe 重複推進時間軸。
    /// 送不出去（訊息建立失敗 / 入列失敗）回 false，呼叫端據此中止本幀處理。
    @discardableResult
    private func sendVideoSequenceHeader(_ format: CMFormatDescription, first: Bool) -> Bool {
        let timestamp = first ? UInt32(videoTimestamp.cumulativeTime * 1000) : 0
        guard let message = RTMPVideoMessage(streamId: id, timestamp: timestamp, formatDescription: format) else {
            invalidateOutput(reason: "video sequence header creation failed")
            return false
        }
        guard doOutput(first ? .zero : .one, chunkStreamId: .video, message: message) else { return false }
        if !firstVideoHeaderQueued {
            firstVideoHeaderQueued = true
            logStartup("VideoHeaderQueued", "bytes=\(message.payload.count)")
        }
        Task { await connection?.log(.debug, "video sequence header queued", detail: "size=\(message.payload.count) first=\(first)") }
        return true
    }

    /// Creates a new stream.
    public init(connection: RTMPConnection, fcPublishName: String? = nil) {
        self.connection = connection
        self.fcPublishName = fcPublishName
        self.requestTimeout = connection.requestTimeout
        Task {
            await connection.addStream(self)
        }
    }

    deinit {
        // 逐層停掉管線：publish task group → output consumer → 輸出佇列 → mixer bridge。
        publishTask?.cancel()
        outputConsumerTask?.cancel()
        outputQueue.invalidate()
        mixerOutputBridge.finish()
        outputs.removeAll()
    }

    /// Plays a live stream from a server.
    public func play(_ arguments: (any Sendable)?...) async throws -> RTMPResponse {
        guard let name = arguments.first as? String else {
            switch readyState {
            case .playing:
                info.resourceName = nil
                return try await close()
            default:
                throw Error.invalidState
            }
        }
        guard pendingPublish == nil else { throw Error.invalidState }
        do {
            // 先建立 output consumer（含世代綁定），再註冊 stream、createStream。
            // 每次 play / publish 都重建 consumer，確保世代與目前連線一致。
            await startOutputConsumer()
            await connection?.addStream(self)
            if id == RTMPStream.defaultID {
                try await createStream()
            }
            // 重新開始輸出：重設格式與 keyframe 等待狀態，強制下一個 GOP 從
            // keyframe 起送。
            waitingForVideoKeyFrame = true
            audioFormat = nil
            videoFormat = nil
            let response = try await withCheckedThrowingContinuation { continuation in
                readyState = .play
                expectedResponse = Code.playStart
                self.continuation?.resume(throwing: Error.invalidState)
                self.continuation = continuation
                Task { await incoming.startRunning() }
                doOutput(.zero, chunkStreamId: .command, message: RTMPCommandMessage(
                    streamId: id,
                    transactionId: 0,
                    objectEncoding: objectEncoding,
                    commandName: "play",
                    commandObject: nil,
                    arguments: arguments
                ))
            }
            startedAt = .init()
            readyState = .playing
            info.resourceName = name
            return response
        } catch {
            Task { await incoming.stopRunning() }
            outgoing.stopRunning()
            readyState = .idle
            throw error
        }
    }

    /// Seeks the keyframe.
    public func seek(_ offset: Double) async throws {
        guard readyState == .playing else {
            throw Error.invalidState
        }
        doOutput(.zero, chunkStreamId: .command, message: RTMPCommandMessage(
            streamId: id,
            transactionId: 0,
            objectEncoding: objectEncoding,
            commandName: "seek",
            commandObject: nil,
            arguments: [offset]
        ))
    }

    /// Sends streaming audio, vidoe and data message from client.
    public func publish(_ name: String?, type: RTMPStream.HowToPublish = .live) async throws -> RTMPResponse {
        guard let name else {
            guard pendingPublish != nil || readyState == .publishing else { throw Error.invalidState }
            return try await close()
        }
        return try await publishAttempt(name, type: type) { try await $0.call("createStream") }
    }

    /// 首次發布與續播共用同一條路徑。只有已確認的發布可以成為下一次續播目標。
    func publishAttempt(_ name: String, type: HowToPublish,
                        createStreamRequest: @Sendable (RTMPConnection) async throws -> RTMPResponse) async throws -> RTMPResponse {
        guard pendingPublish == nil, readyState == .idle, continuation == nil,
              let connection else { throw Error.invalidState }
        try Task.checkCancellation()
        let attempt = UUID()
        pendingPublish = attempt
        do {
            await startOutputConsumer()
            await connection.addStream(self)
            guard pendingPublish == attempt else { throw CancellationError() }
            if id == RTMPStream.defaultID {
                try await withTaskCancellationHandler {
                    try await createStream(request: createStreamRequest)
                } onCancel: {
                    Task { await self.cancelPublish(attempt) }
                }
            }
            guard pendingPublish == attempt else { throw CancellationError() }
            await connection.beginStartupDiagnostics()
            try Task.checkCancellation()
            guard pendingPublish == attempt else { throw CancellationError() }
            let response: RTMPResponse = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { reply in
                    readyState = .publish
                    expectedResponse = .publishStart
                    continuation = reply
                    guard doOutput(.zero, chunkStreamId: .command, message: RTMPCommandMessage(
                        streamId: id, transactionId: 0, objectEncoding: objectEncoding,
                        commandName: "publish", commandObject: nil, arguments: [name, type.rawValue]
                    )) else {
                        reply.resume(throwing: Error.connectionLost(nil))
                        continuation = nil
                        return
                    }
                    Task { await connection.log(.debug, "publish: command sent, waiting for response") }
                }
            } onCancel: {
                Task { await self.cancelPublish(attempt) }
            }
            try Task.checkCancellation()
            guard pendingPublish == attempt, readyState == .publish else { throw CancellationError() }
            pendingPublish = nil
            audioFormat = nil
            videoFormat = nil
            waitingForVideoKeyFrame = true
            hasSentVideoFrame = false
            info.resourceName = name
            howToPublish = type
            lastPublishName = name
            lastPublishType = type
            startedAt = .init()
            hasSentMetadata = false
            metadataIncludesVideo = false
            audioHeaders = .init()
            startOutgoing(confirmed: true)
            readyState = .publishing
            sendMetadataIfNeeded()
            startPublishTasks()
            return response
        } catch {
            if pendingPublish == attempt {
                await rollbackPublish(error)
                await connection.log(.warn, "publish: rolled back", detail: "errorType=\(Swift.type(of: error)) resumable=\(hasResumeTarget)", always: true)
            }
            throw error
        }
    }

    private func cancelPublish(_ attempt: UUID) async {
        guard pendingPublish == attempt else { return }
        await rollbackPublish(CancellationError())
    }

    /// 先回復本地狀態，再通知同一條連線釋放 server stream，不等待 Unpublish.Success。
    private func rollbackPublish(_ error: any Swift.Error) async {
        let streamID = id
        let generation = connectionOutputGeneration
        abortPublish(error)
        await releaseStreamID(streamID, generation: generation)
    }

    private func releaseStreamID(_ streamID: UInt32, generation: UInt64?) async {
        guard streamID != RTMPStream.defaultID, let generation else { return }
        _ = await connection?.doOutput(.zero, chunkStreamId: .command, message: RTMPCommandMessage(
            streamId: 0, transactionId: 0, objectEncoding: objectEncoding, commandName: "deleteStream",
            commandObject: nil, arguments: [Double(streamID)]
        ), expectedGeneration: generation)
    }

    /// 同步撤銷本次請求，避免舊 catch 清理到下一次發布。斷線重試保留已確認的目標。
    private func abortPublish(_ error: any Swift.Error) {
        pendingPublish = nil
        continuation?.resume(throwing: error)
        continuation = nil
        stopOutputConsumer()
        audioHeaders = .init()
        info.resourceName = nil
        id = RTMPStream.defaultID
        readyState = .idle
    }

    /// Stops playing or publishing and makes available other uses.
    public func close() async throws -> RTMPResponse {
        if pendingPublish != nil {
            lastPublishName = nil
            await rollbackPublish(CancellationError())
            return RTMPResponse(status: nil)
        }
        guard readyState == .playing || readyState == .publishing else {
            throw Error.invalidState
        }
        // 不在停止與設定 close 回覆之間讓出 actor，避免與重建交錯。
        logStartup("StreamClosing", "state=\(readyState)")
        lastPublishName = nil
        stopPublishTasks()
        outgoing.stopRunning()
        audioHeaders = .init()
        return try await withCheckedThrowingContinuation { continutation in
            self.continuation?.resume(throwing: Error.invalidState)
            self.continuation = continutation
            switch readyState {
            case .playing:
                expectedResponse = Code.playStop
            case .publishing:
                expectedResponse = Code.unpublishSuccess
            default:
                break
            }
            Task { await incoming.stopRunning() }
            doOutput(.zero, chunkStreamId: .command, message: RTMPCommandMessage(
                streamId: id,
                transactionId: 0,
                objectEncoding: objectEncoding,
                commandName: "closeStream",
                commandObject: nil,
                arguments: []
            ))
            readyState = .idle
        }
    }

    /// Sends a message on a published stream to all subscribing clients.
    ///
    /// ```
    /// // To add a metadata to a live stream sent to an RTMP Service.
    /// stream.send("@setDataFrame", "onMetaData", metaData)
    /// // To clear a metadata that has already been set in the stream.
    /// stream.send("@clearDataFrame", "onMetaData");
    /// ```
    ///
    /// - Parameters:
    ///   - handlerName: The message to send.
    ///   - arguments: Optional arguments.
    ///   - isResetTimestamp: A workaround option for sending timestamps as 0 in some services.
    public func send(_ handlerName: String, arguments: (any Sendable)?..., isResetTimestamp: Bool = false) throws {
        guard readyState == .publishing else {
            throw Error.invalidState
        }
        if isResetTimestamp {
            dataTimestamps[handlerName] = nil
        }
        let dataWasSent = dataTimestamps[handlerName] == nil ? false : true
        let timestmap: UInt32 = dataWasSent ? UInt32((dataTimestamps[handlerName]?.timeIntervalSinceNow ?? 0) * -1000) : UInt32(startedAt.timeIntervalSinceNow * -1000)
        doOutput(
            dataWasSent ? RTMPChunkType.one : RTMPChunkType.zero,
            chunkStreamId: .data,
            message: RTMPDataMessage(
                streamId: id,
                objectEncoding: objectEncoding,
                timestamp: timestmap,
                handlerName: handlerName,
                arguments: arguments
            )
        )
        dataTimestamps[handlerName] = .init()
    }

    /// Incoming audio plays on a stream or not.
    public func receiveAudio(_ receiveAudio: Bool) async throws {
        guard readyState == .playing else {
            throw Error.invalidState
        }
        doOutput(.zero, chunkStreamId: .command, message: RTMPCommandMessage(
            streamId: id,
            transactionId: 0,
            objectEncoding: objectEncoding,
            commandName: "receiveAudio",
            commandObject: nil,
            arguments: [receiveAudio]
        ))
    }

    /// Incoming video plays on a stream or not.
    public func receiveVideo(_ receiveVideo: Bool) async throws {
        guard readyState == .playing else {
            throw Error.invalidState
        }
        doOutput(.zero, chunkStreamId: .command, message: RTMPCommandMessage(
            streamId: id,
            transactionId: 0,
            objectEncoding: objectEncoding,
            commandName: "receiveVideo",
            commandObject: nil,
            arguments: [receiveVideo]
        ))
    }

    /// Pauses playback a  stream or not.
    public func pause(_ paused: Bool) async throws -> RTMPResponse {
        guard readyState == .playing else {
            throw Error.invalidState
        }
        let response = try await withCheckedThrowingContinuation { continuation in
            expectedResponse = isPaused ? Code.pauseNotify : Code.unpauseNotify
            self.continuation?.resume(throwing: Error.invalidState)
            self.continuation = continuation
            doOutput(.zero, chunkStreamId: .command, message: RTMPCommandMessage(
                streamId: id,
                transactionId: 0,
                objectEncoding: objectEncoding,
                commandName: "pause",
                commandObject: nil,
                arguments: [paused, floor(startedAt.timeIntervalSinceNow * -1000)]
            ))
        }
        isPaused = paused
        return response
    }

    /// Pauses or resumes playback of a stream.
    public func togglePause() async throws -> RTMPResponse {
        try await pause(!isPaused)
    }

    /// 把一則已組好的 chunk 放進 stream 輸出佇列（仍待 consumer hop 到 connection）。
    /// 回傳 false 代表這則沒進佇列（未連線 / 佇列關閉 / 佇列滿），呼叫端必須視為
    /// 「輸出已中斷」。佇列滿或終止時 enqueue 會作廢整個 epoch，這裡再觸發
    /// invalidateOutput 把管線與 transport 一併收掉。
    @discardableResult
    func doOutput(_ type: RTMPChunkType, chunkStreamId: RTMPChunkStreamId, message: some RTMPMessage) -> Bool {
        guard connection != nil, outputQueue.isOpen else { return false }
        guard outputQueue.enqueue(RTMPOutputItem(type: type, chunkStreamId: chunkStreamId, message: message)) else {
            invalidateOutput(reason: "stream output lost message on \(chunkStreamId)")
            return false
        }
        return true
    }

    func dispatch(_ message: some RTMPMessage, type: RTMPChunkType) {
        info.byteCount += message.payload.count
        switch message {
        case let message as RTMPCommandMessage:
            let response = RTMPResponse(message)
            switch message.commandName {
            case "onStatus":
                // connection 派送後可能已切換 stream，重新核對延遲的回覆。
                guard message.streamId == id else { return }
                switch response.status?.level {
                case "status":
                    // During playback, only NetStream.Play.Start is awaited, as it follows the next sequence.
                    // 1. NetStream.Play.Rest
                    // 2. NetStream.Play.Start
                    if let code = response.status?.code, expectedResponse?.rawValue == code {
                        continuation?.resume(returning: response)
                        continuation = nil
                    }
                default:
                    continuation?.resume(throwing: Error.requestFailed(response: response))
                    continuation = nil
                }
                _ = response.status.map {
                    statusContinuation?.yield($0)
                }
            default:
                logger.info(message)
            }
        case let message as RTMPAudioMessage:
            append(message, type: type)
        case let message as RTMPVideoMessage:
            append(message, type: type)
        case let message as RTMPDataMessage:
            switch message.handlerName {
            case "onMetaData":
                metadata = message.arguments[0] as? AMFArray ?? .init(count: 0)
            case "|RtmpSampleAccess":
                audioSampleAccess = message.arguments[0] as? Bool ?? true
                videoSampleAccess = message.arguments[1] as? Bool ?? true
            default:
                break
            }
        case let message as RTMPUserControlMessage:
            switch message.event {
            case .bufferEmpty:
                statusContinuation?.yield(Code.bufferEmpty.status(""))
            case .bufferFull:
                statusContinuation?.yield(Code.bufferFull.status(""))
            default:
                break
            }
        default:
            break
        }
    }

    private static let createStreamMaxRetries = 3
    private static let createStreamRetryDelayNanos: UInt64 = 500_000_000

    func createStream(retryCount: Int = RTMPStream.createStreamMaxRetries,
                      request: @Sendable (RTMPConnection) async throws -> RTMPResponse = { try await $0.call("createStream") }) async throws {
        let owner = pendingPublish
        let generation = connectionOutputGeneration
        guard id == RTMPStream.defaultID else {
            return
        }
        if let fcPublishName {
            do {
                try await connection?.sendCommand("releaseStream", arguments: fcPublishName)
                try await connection?.sendCommand("FCPublish", arguments: fcPublishName)
            } catch {
                await connection?.log(.error, "createStream: FMLE preamble failed", detail: "\(error)")
            }
        }
        var lastError: any Swift.Error = Error.invalidState
        for attempt in 1...retryCount {
            try Task.checkCancellation()
            do {
                guard owner == pendingPublish, let transport = connection else { throw CancellationError() }
                let response = try await request(transport)
                guard let first = response.arguments.first as? Double,
                      let createdID = UInt32(exactly: first), createdID != RTMPStream.defaultID else {
                    await connection?.log(.error, "createStream: missing stream id (attempt \(attempt)/\(retryCount))", detail: "arguments=\(response.arguments.count)")
                    lastError = RTMPConnection.Error.requestTimedOut
                    continue
                }
                guard owner == pendingPublish, !Task.isCancelled else {
                    // 停止後才收到 createStream 回覆。只釋放原連線剛分配的 ID。
                    await releaseStreamID(createdID, generation: generation)
                    throw CancellationError()
                }
                id = createdID
                readyState = .idle
                await connection?.log(.info, "createStream: stream id", detail: "\(id)")
                return
            } catch {
                if error is CancellationError || owner != pendingPublish { throw CancellationError() }
                lastError = error
                try Task.checkCancellation()
                if case RTMPConnection.Error.requestFailed = error { throw error }
                await connection?.log(.error, "createStream: failed (attempt \(attempt)/\(retryCount))", detail: "\(error)")
                if attempt < retryCount {
                    try await Task.sleep(nanoseconds: RTMPStream.createStreamRetryDelayNanos)
                }
            }
        }
        throw lastError
    }

    func closeForTransport(underlyingError: (any Swift.Error)?) async {
        if pendingPublish != nil {
            // 網路斷線與使用者主動 close 不同，續播尚未成功也要保留上次目標。
            abortPublish(Error.connectionLost(underlyingError))
        } else if readyState == .publishing {
            await deleteStream(underlyingError: underlyingError)
        } else {
            _ = try? await close()
        }
    }

    func deleteStream(underlyingError: (any Swift.Error)? = nil) async {
        // 不要求 fcPublishName：重連 teardown 時也要停止管線，
        // 且不能清除 lastPublishName（resumePublishing 需要它）。
        // 依序停：publish task group → 編碼器 → 排空並作廢 output consumer。
        stopPublishTasks()
        outgoing.stopRunning()
        audioHeaders = .init()
        await connection?.log(.info, "deleteStream step: pipeline stopped", always: true)
        // 正常停止保留已入列尾幀；若傳輸已壞，connection 的世代檢查會拒絕它們。
        // 排空完成才作廢此 consumer，後續重連不可沿用任何舊輸出工作。
        await finishOutputConsumer()
        await connection?.log(.info, "deleteStream step: output consumer finished", always: true)
        // 清理 publish/play 等待中的 pending continuation，
        // 讓 withCheckedThrowingContinuation 正常結束（避免 task 洩漏 + 重連後 invalidState）。
        // 傳遞底層錯誤（如 ENOSR），不只丟 .invalidState。
        let rtmpError: RTMPStream.Error = underlyingError.map { .connectionLost($0) } ?? .invalidState
        continuation?.resume(throwing: rtmpError)
        continuation = nil
        if let fcPublishName, readyState == .publishing {
            async let _ = try? connection?.call("FCUnpublish", arguments: fcPublishName)
            async let _ = try? connection?.call("deleteStream", arguments: id)
        }
    }

    private func append(_ message: RTMPAudioMessage, type: RTMPChunkType) {
        audioTimestamp.update(message, chunkType: type)
        guard message.codec.isSupported else {
            return
        }
        switch message.payload[1] {
        case RTMPAACPacketType.seq.rawValue:
            audioFormat = message.makeAudioFormat()
        case RTMPAACPacketType.raw.rawValue:
            if audioFormat == nil {
                audioFormat = message.makeAudioFormat()
            }
            if let audioBuffer {
                message.copyMemory(audioBuffer)
                Task { await incoming.append(audioBuffer, when: audioTimestamp.value) }
            }
        default:
            break
        }
    }

    private func append(_ message: RTMPVideoMessage, type: RTMPChunkType) {
        videoTimestamp.update(message, chunkType: type)
        guard RTMPTagType.video.headerSize <= message.payload.count && message.isSupported else {
            return
        }
        if message.isExHeader {
            // IsExHeader for Enhancing RTMP, FLV
            switch message.packetType {
            case RTMPVideoPacketType.sequenceStart.rawValue:
                videoFormat = message.makeFormatDescription()
            case RTMPVideoPacketType.codedFrames.rawValue:
                Task { await incoming.append(message, presentationTimeStamp: videoTimestamp.value, formatDesciption: videoFormat) }
            case RTMPVideoPacketType.codedFramesX.rawValue:
                Task { await incoming.append(message, presentationTimeStamp: videoTimestamp.value, formatDesciption: videoFormat) }
            default:
                break
            }
        } else {
            switch message.packetType {
            case RTMPAVCPacketType.seq.rawValue:
                videoFormat = message.makeFormatDescription()
            case RTMPAVCPacketType.nal.rawValue:
                Task { await incoming.append(message, presentationTimeStamp: videoTimestamp.value, formatDesciption: videoFormat) }
            default:
                break
            }
        }
    }

    private func logStartup(_ event: String, _ detail: String, warning: Bool = false) {
        let fields = "event=\(event) generation=\(publishGeneration) uptime=\(ProcessInfo.processInfo.systemUptime) \(detail)"
        Task { [weak connection] in
            await connection?.log(warning ? .warn : .info, "PublishStartup", detail: fields, always: true)
        }
    }

    private func startOutgoing(confirmed: Bool) {
        publishGeneration &+= 1
        let generation = publishGeneration
        firstAudioQueued = false
        firstVideoQueued = false
        firstVideoHeaderQueued = false
        logStartup(confirmed ? "PublishConfirmed" : "PipelineRestart", "streamID=\(id)")
        outgoing.setVideoCodecLogHandler { [weak connection] message in
            guard let connection else { return }
            let detail = "generation=\(generation) uptime=\(ProcessInfo.processInfo.systemUptime)"
            let startup = message.hasPrefix("event=FirstVideo") || message.hasPrefix("VideoSession event=start")
            Task { await connection.log(.info, "VideoCodec: \(message)", detail: detail, always: startup) }
        }
        outgoing.startRunning()
    }

    private func startPublishTasks() {
        publishTask?.cancel()
        // startOutgoing 已建立新世代：舊 task group 尚未真正結束前，其 append/encode 會被
        // generation 檢查擋掉，不會混進新管線。
        lastVideoDiagnosticSnapshot = nil
        encodingTracker.reset(generation: publishGeneration)
        videoOutputDiagnostics.record(.publishStarted)
        let generation = publishGeneration
        waitingForVideoKeyFrame = true

        let (audioStream, audioContinuation) = AsyncStream.makeStream(
            of: (AVAudioPCMBuffer, AVAudioTime).self,
            bufferingPolicy: .bufferingNewest(16)
        )
        mixerOutputBridge.setAudioContinuation(audioContinuation)
        Task { await connection?.log(.info, "startPublishTasks: bridge continuations set") }

        let videoOutput = outgoing.videoOutputStream
        let audioOutput = outgoing.audioOutputStream
        let (videoInput, videoInputGeneration) = outgoing.prepareVideoInputStreamWithGeneration()

        publishTask = Task { [weak self] in
            guard let self else { return }
            await connection?.log(.info, "startPublishTasks: task started", always: true)
            await self.logVideoQueueDiagnostics(generation: generation)
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    while !Task.isCancelled {
                        // VideoQueue 摘要每 15 秒一筆；異常仍由事件日誌即時記錄。
                        do { try await Task.sleep(nanoseconds: 15_000_000_000) }
                        catch { break }
                        await self.logVideoQueueDiagnostics(generation: generation)
                    }
                }
                group.addTask {
                    for await (buffer, when) in audioStream {
                        await self.appendPublishedAudio(buffer, when: when, generation: generation)
                    }
                }
                group.addTask {
                    for await (buffer, when) in audioOutput {
                        await self.appendPublishedAudio(buffer, when: when, generation: generation)
                    }
                }
                group.addTask {
                    for await sampleBuffer in videoOutput {
                        await self.appendPublishedVideo(sampleBuffer, generation: generation)
                    }
                }
                group.addTask {
                    for await video in videoInput {
                        guard !Task.isCancelled else { break }
                        // 直接在輸入工作編碼；OutgoingStream 會在 codec 鎖內驗證世代。
                        self.outgoing.append(video: video, generation: videoInputGeneration)
                    }
                }
            }
            await connection?.log(.info, "startPublishTasks: task ended", always: true)
        }
    }

    /// 統一唯讀入口，不等待 RTMP 或 Mixer actor；UI 與日誌可各自保存前次快照。
    public nonisolated func videoPipelineSnapshot() -> VideoPipelineSnapshot {
        let settings = outgoing.videoSettings
        return mixerOutputBridge.snapshot(encoderInput: outgoing.videoQueueSnapshot(),
            encoder: outgoing.videoEncoderSnapshot,
            encoderPendingFrames: outgoing.videoEncoderPendingFrames,
            output: videoOutputDiagnostics.snapshot(),
            expectedFrameRate: settings.expectedFrameRate,
            maxFrameDelayCount: settings.maxFrameDelayCount)
    }

    /// 取得實際壓縮輸出格式與累計量；呼叫端可每數秒取樣，不必取走媒體樣本。
    /// - Returns: 本發布世代的觀測值；尚未產出為 nil，停止時清空。不表示網路送達。
    public func encodingDiagnostics() -> RTMPEncodingDiagnostics {
        encodingTracker.snapshot(isPublishing: readyState == .publishing)
    }

    private func logVideoQueueDiagnostics(generation: UInt64) async {
        guard generation == publishGeneration, !Task.isCancelled else { return }
        let snapshot = videoPipelineSnapshot()
        let detail = "publish=\(generation) " + snapshot.summary(since: lastVideoDiagnosticSnapshot)
        lastVideoDiagnosticSnapshot = snapshot
        await connection?.log(.info, "VideoQueue", detail: detail, always: true)
        await logVideoStreamDiagnostics(snapshot)
    }

    /// AsyncStream 兩端的近似流量；yielded 是編碼器交付，consumed 是 RTMPStream 收到。
    /// 兩者不是同一個 tracker，差值只能當作 in-flight 估計，不能當掉幀數。
    private func logVideoStreamDiagnostics(_ snapshot: VideoPipelineSnapshot) async {
        let encoder = snapshot.encoder?.events ?? [:]
        let output = snapshot.output?.events ?? [:]
        let yielded = encoder[VideoPipelineEvent.encoderDelivered.rawValue]?.count ?? 0
        let rejected = encoder[VideoPipelineEvent.encoderYieldRejected.rawValue]?.count ?? 0
        let consumed = output[VideoPipelineEvent.encodedReceived.rawValue]?.count ?? 0
        let inFlight = yielded >= consumed ? yielded - consumed : 0
        await connection?.log(.info, "VideoStream",
            detail: "yielded=\(yielded) yieldRejected=\(rejected) consumed=\(consumed) inFlightApprox=\(inFlight)",
            always: true)
    }

    private func stopPublishTasks() {
        if publishTask != nil {
            videoOutputDiagnostics.record(.publishStopped)
            let final = "publish=\(publishGeneration) " + videoPipelineSnapshot().summary(since: lastVideoDiagnosticSnapshot)
            let connection = self.connection
            Task { await connection?.log(.info, "VideoQueue stop", detail: final, always: true) }
        }
        // +1 並重設 keyframe 等待：所有舊世代 task 立即失效。
        lastVideoDiagnosticSnapshot = nil
        publishGeneration &+= 1
        encodingTracker.reset(generation: publishGeneration)
        outgoing.invalidateVideoInputGeneration()
        waitingForVideoKeyFrame = true
        publishTask?.cancel()
        publishTask = nil
        mixerOutputBridge.finish()
    }

    // 進入 RTMP actor 的音訊／編碼影格先驗證發布世代、取消狀態與推流狀態。
    // 原始影格的 encode 不經此 actor，由 OutgoingStream 在 codec 鎖內另驗世代。

    private func appendPublishedVideo(_ sample: CMSampleBuffer, generation: UInt64) {
        guard generation == publishGeneration, !Task.isCancelled, readyState == .publishing else { return }
        append(sample)
    }

    private func appendPublishedAudio(_ buffer: AVAudioBuffer, when: AVAudioTime, generation: UInt64) {
        guard generation == publishGeneration, !Task.isCancelled, readyState == .publishing else { return }
        append(buffer, when: when)
    }

    /// 停止 stream 輸出 consumer 並作廢輸出 epoch。同時清掉 connectionOutputGeneration，
    /// 之後新 consumer 會重新向 connection 取世代。
    private func stopOutputConsumer() {
        outputConsumerTask?.cancel()
        outputConsumerTask = nil
        outputQueue.invalidate()
        connectionOutputGeneration = nil
    }

    /// 正常拆除時等待尾幀排空。await 期間若另一個流程已建立新佇列，
    /// 舊拆除流程不得再 cancel 新 consumer；因此排完後還要確認同一世代。
    private func finishOutputConsumer() async {
        let generation = outputGeneration
        let task = outputConsumerTask
        outputQueue.finish()
        await connection?.log(.info, "finishOutputConsumer step: awaiting consumer", always: true)
        await task?.value
        await connection?.log(.info, "finishOutputConsumer step: consumer finished", always: true)
        guard generation == outputGeneration else { return }
        stopOutputConsumer()
    }

    /// 啟動 stream 輸出 consumer：把 outputQueue 的 RTMPOutputItem 逐筆 hop 到
    /// connection 的 doOutput 送出。啟動時記下 connection 當下的世代；consumer
    /// 每次送出都帶此世代，重連後 connection 世代改變即拒收（雙重把關）。
    private func startOutputConsumer() async {
        stopOutputConsumer()
        let generation = outputGeneration
        guard let connection else { return }
        let connectionGeneration = await connection.outputGeneration
        // await 途中世代可能又變（另一次 start/stop），確認無誤才繼續。
        guard generation == outputGeneration else { return }
        connectionOutputGeneration = connectionGeneration
        let stream = outputQueue.start()
        let queueGeneration = outputGeneration
        outputConsumerTask = Task { [weak self] in
            for await item in stream {
                guard !Task.isCancelled, let self else { break }
                await self.sendOutput(item, generation: queueGeneration, connectionGeneration: connectionGeneration)
            }
        }
    }

    private func sendOutput(_ item: RTMPOutputItem, generation: UInt64, connectionGeneration: UInt64) async {
        // 本地雙重檢查後才 hop；hop 到 connection 後它會再驗一次世代。
        // stale consumer 絕不能把訊息送進新連線。
        guard generation == outputGeneration, !Task.isCancelled, let connection else { return }
        let length = await connection.doOutput(item.type, chunkStreamId: item.chunkStreamId,
                                              message: item.message, expectedGeneration: connectionGeneration)
        // doOutput 內可能因失敗而作廢世代；世代不符就不再累加 byteCount。
        guard generation == outputGeneration else { return }
        if item.chunkStreamId == .video {
            videoOutputDiagnostics.record(length > 0 ? .connectionVideoAccepted : .connectionVideoRejected)
        }
        appendByteCount(length)
    }

    /// 輸出連續性中斷的統一收尾：停 consumer + 停 publish + 停編碼器，並通知
    /// connection 關閉當下 transport（帶世代，避免誤關新連線）。之後由 connection
    /// 的 recv loop 走既有重連路徑。
    private func invalidateOutput(reason: String) {
        let generation = connectionOutputGeneration
        let connection = connection
        stopOutputConsumer()
        stopPublishTasks()
        outgoing.stopRunning()
        if let generation {
            Task { await connection?.invalidateOutput(expectedGeneration: generation, reason: reason) }
        }
    }

    private func appendByteCount(_ length: Int) {
        info.byteCount += length
    }

    private func sendMetadataIfNeeded(videoFormat: CMFormatDescription? = nil) {
        let includesVideo = videoFormat != nil || outgoing.videoInputFormat != nil || hasDeclaredVideoMetadata
        guard !hasSentMetadata || includesVideo && !metadataIncludesVideo else {
            return
        }
        metadata = makeMetadata(videoFormat: videoFormat)
        let handlerName = "@setDataFrame"
        let now = Date()
        let timestamp: UInt32
        if let lastSentAt = dataTimestamps[handlerName] {
            timestamp = UInt32(now.timeIntervalSince(lastSentAt) * 1000)
        } else {
            timestamp = 0
        }
        doOutput(
            hasSentMetadata ? .one : .zero,
            chunkStreamId: .data,
            message: RTMPDataMessage(
                streamId: id,
                objectEncoding: objectEncoding,
                timestamp: timestamp,
                handlerName: handlerName,
                arguments: ["onMetaData", metadata]
            )
        )
        dataTimestamps[handlerName] = now
        hasSentMetadata = true
        metadataIncludesVideo = includesVideo
    }

    private var hasDeclaredVideoMetadata: Bool {
        outgoing.videoSettings.expectedFrameRate != nil || 0 < outgoing.videoSettings.frameInterval
    }

    /// Creates flv metadata for a stream.
    private func makeMetadata(videoFormat: CMFormatDescription? = nil) -> AMFArray {
        // https://github.com/shogo4405/HaishinKit.swift/issues/1410
        var metadata: AMFObject = ["duration": 0]
        if videoFormat != nil || outgoing.videoInputFormat != nil || hasDeclaredVideoMetadata {
            if let videoFormat {
                let dimensions = CMVideoFormatDescriptionGetDimensions(videoFormat)
                metadata["width"] = dimensions.width
                metadata["height"] = dimensions.height
            } else {
                metadata["width"] = outgoing.videoSettings.videoSize.width
                metadata["height"] = outgoing.videoSettings.videoSize.height
            }
            metadata["videocodecid"] = outgoing.videoSettings.format.codecid
            metadata["videodatarate"] = outgoing.videoSettings.bitRate / 1000
            if let expectedFrameRate = outgoing.videoSettings.expectedFrameRate {
                metadata["framerate"] = expectedFrameRate
            } else if 0 < outgoing.videoSettings.frameInterval {
                metadata["framerate"] = 1.0 / outgoing.videoSettings.frameInterval
            }
        }
        metadata["audiocodecid"] = outgoing.audioSettings.format.codecid
        metadata["audiodatarate"] = outgoing.audioSettings.bitRate / 1000
        if let audioFormat = outgoing.audioInputFormat?.audioStreamBasicDescription {
            metadata["audiosamplerate"] = outgoing.audioSettings.format.makeSampleRate(
                audioFormat.mSampleRate,
                output: outgoing.audioSettings.sampleRate
            )
        }
        return AMFArray(metadata)
    }
}

extension RTMPStream: _Stream {
    public func setAudioSettings(_ audioSettings: AudioCodecSettings) throws {
        guard Self.supportedAudioCodecs.contains(audioSettings.format) else {
            throw Error.unsupportedCodec
        }
        outgoing.audioSettings = audioSettings
    }

    public func setVideoSettings(_ videoSettings: VideoCodecSettings) throws {
        guard Self.supportedVideoCodecs.contains(videoSettings.format) else {
            throw Error.unsupportedCodec
        }
        outgoing.videoSettings = videoSettings
        // Scale the socket OOM guard to the current bitrate so a large keyframe
        // still in flight during a network stall is absorbed, not shed.
        backpressureSignal?.updateVideoSettings(bitRate: videoSettings.bitRate, maxKeyFrameInterval: videoSettings.maxKeyFrameIntervalDuration)
    }

    /// Ensures the current video codec is supported by the server.
    /// Falls back to H.264 if the server does not support HEVC/VP9/AV1.
    /// Returns true if no fallback was needed.
    @discardableResult
    public func ensureVideoCodecSupported(by connection: RTMPConnection) async -> Bool {
        let supportedCodecs = await connection.serverSupportedVideoCodecs
        guard !supportedCodecs.isEmpty else {
            return true
        }
        var settings = outgoing.videoSettings
        switch settings.format {
        case .hevc:
            guard !supportedCodecs.contains("hvc1") else {
                return true
            }
            settings.format = .h264
            settings.profileLevel = kVTProfileLevel_H264_High_AutoLevel as String
            await connection.log(.warn, "HEVC not supported by server, fallback to H.264")
        default:
            return true
        }
        try? setVideoSettings(settings)
        return false
    }

    public func append(_ sampleBuffer: CMSampleBuffer) {
        switch sampleBuffer.formatDescription?.mediaType {
        case .video:
            if sampleBuffer.formatDescription?.isCompressed == true {
                videoOutputDiagnostics.record(.encodedReceived)
                guard readyState == .publishing, outputQueue.isOpen else {
                    videoOutputDiagnostics.record(.outputUnavailable)
                    return
                }
                encodingTracker.record(video: sampleBuffer)
                if auditedVideoGeneration != publishGeneration, let format = sampleBuffer.formatDescription {
                    auditedVideoGeneration = publishGeneration
                    auditFirstEncodedVideo(sampleBuffer, format: format)
                }
                let isKeyFrame = !sampleBuffer.isNotSync
                // 編碼格式變了（重新協商 / 換 session）等同 GOP 重新開始，必須重新等 keyframe。
                if videoFormat != sampleBuffer.formatDescription { waitingForVideoKeyFrame = true }
                // 在等 keyframe 時，非 keyframe 一律不送：下游此刻缺 SPS/PPS 與
                // 參考幀，送 P 幀只會解出壞畫面。
                guard !waitingForVideoKeyFrame || isKeyFrame else {
                    videoOutputDiagnostics.record(.keyFrameSuppressed)
                    return
                }
                let recovering = waitingForVideoKeyFrame
                // 已在正常輸出（非 recovering）、格式未變、又是 keyframe：
                // 於每個 sync 前重送一次 sequence header。原因是下游 / server 端
                // 的 fallback 可能在我們無感的情況下換掉 SPS/PPS，週期性重送確保
                // 解碼端拿到正確參數。
                let repeatHeader = isKeyFrame && !recovering && videoFormat == sampleBuffer.formatDescription
                if recovering {
                    // 讓下面的 videoFormat didSet 把 header 當「第一次」重送（type-0 位置）。
                    videoFormat = nil
                }
                let decodeTimeStamp = sampleBuffer.decodeTimeStamp.isValid ? sampleBuffer.decodeTimeStamp : sampleBuffer.presentationTimeStamp
                sendMetadataIfNeeded(videoFormat: sampleBuffer.formatDescription)
                // sequence header 必須在時間戳推進「之前」送出：這樣 type-0 header
                // 帶的是前一顆 frame 的 wire 位置，接著的 type-1 frame 再加自己的
                // delta，時間軸才不會重複計算。同理，週期性 keyframe 前的重送也用
                // type-1（delta 0），不推進時間軸。
                if repeatHeader, let format = sampleBuffer.formatDescription,
                   !sendVideoSequenceHeader(format, first: false) { return }
                videoFormat = sampleBuffer.formatDescription
                // 送 header 期間佇列可能已作廢（例如輸出失敗），再次確認。
                guard outputQueue.isOpen else { return }
                // 保留編碼器交付的 DTS；輸出回呼先後不代表來源時鐘偏移。
                let timedelta = videoTimestamp.update(decodeTimeStamp, source: "video", originalSeconds: decodeTimeStamp.seconds, preserveForwardGaps: true, maxForwardGapSeconds: videoGapCompressionLimit)
                frameCount += 1
                // composition time = wire PTS − wire DTS（保證 ≥ 0）。無 B-frame 時
                // PTS == DTS 故為 0；composition time 僅反映編碼重排，不混入跨軌補償
                // （舊寫法以未補償 PTS 減已補償 updatedAt 會得到負 CTS，下游丟幀）。
                // 計算抽到 RTMPVideoCompositionTime 以便單元測試。
                let compositionTime = sampleBuffer.getCompositionTime(RTMPVideoMessage.ctsOffset)
                guard let message = RTMPVideoMessage(streamId: id, timestamp: timedelta, compositionTime: compositionTime, sampleBuffer: sampleBuffer) else {
                        // 訊息組不出來（通常是格式異常）：視為輸出中斷，走統一收尾。
                        videoOutputDiagnostics.record(.messageCreationFailed)
                        invalidateOutput(reason: "video message creation failed")
                        return
                    }
                    // 只有實際入列（doOutput == true）才視為送出成功。這正是
                    // 「請求不等於成功」在 stream 層的體現：入列失敗就維持等 keyframe。
                    let accepted = doOutput(.one, chunkStreamId: .video, message: message)
                    encodingTracker.recordTiming(video: true, pts: sampleBuffer.presentationTimeStamp.seconds,
                        dts: sampleBuffer.decodeTimeStamp.isValid ? sampleBuffer.decodeTimeStamp.seconds : nil,
                        generatedDTS: videoTimestamp.cumulativeTime,
                        compositionSeconds: Double(compositionTime) / 1000, accepted: accepted)
                    if accepted {
                        if !firstVideoQueued && isKeyFrame {
                            firstVideoQueued = true
                            logStartup("FirstKeyframeQueued", "pts=\(sampleBuffer.presentationTimeStamp.seconds) bytes=\(message.payload.count)")
                        }
                        videoSentBytes += message.payload.count
                        hasSentVideoFrame = true
                        videoOutputDiagnostics.record(.videoQueued)
                        waitingForVideoKeyFrame = false
                        if recovering {
                            // 從「等 keyframe」恢復的第一顆已排入：記錄解碼邊界，便於
                            // 事後追蹤重連/恢復發生的時間點。
                            let generation = publishGeneration
                            let dimensions = sampleBuffer.formatDescription.map { CMVideoFormatDescriptionGetDimensions($0) }
                            let dts = sampleBuffer.decodeTimeStamp.isValid ? String(sampleBuffer.decodeTimeStamp.seconds) : "unavailable"
                            let detail = "generation=\(generation) pts=\(sampleBuffer.presentationTimeStamp.seconds) dts=\(dts)" +
                                " keyFrame=\(isKeyFrame) size=\(dimensions?.width ?? 0)x\(dimensions?.height ?? 0)" +
                                " payloadBytes=\(message.payload.count) dataReady=\(CMSampleBufferDataIsReady(sampleBuffer))"
                            Task { await connection?.log(.info, "Video decode boundary queued", detail: detail, always: true) }
                        }
                    } else {
                        videoOutputDiagnostics.record(.videoQueueRejected)
                    }
                } else {
                videoInputFrames += 1
                if sampleBuffer.formatDescription?.isCompressed == false {
                    lastVideoInputPTSSeconds = sampleBuffer.presentationTimeStamp.seconds
                }
                // Network congestion: skip the encoder feed (pre-encode drop),
                // keep the local preview.
                if backpressureSignal?.shouldDropVideoFrame() == true {
                    if sampleBuffer.formatDescription?.isCompressed == false {
                        outputs.forEach {
                            switch sampleBuffer.formatDescription?.mediaType {
                            case .audio:
                                if audioSampleAccess {
                                    $0.stream(self, didOutput: sampleBuffer)
                                }
                            case .video:
                                if videoSampleAccess || ($0 is View) {
                                    $0.stream(self, didOutput: sampleBuffer)
                                }
                            default:
                                $0.stream(self, didOutput: sampleBuffer)
                            }
                        }
                    }
                } else {
                    outgoing.append(sampleBuffer)
                    if sampleBuffer.formatDescription?.isCompressed == false {
                        outputs.forEach {
                            switch sampleBuffer.formatDescription?.mediaType {
                            case .audio:
                                if audioSampleAccess {
                                    $0.stream(self, didOutput: sampleBuffer)
                                }
                            case .video:
                                if videoSampleAccess || ($0 is View) {
                                    $0.stream(self, didOutput: sampleBuffer)
                                }
                            default:
                                $0.stream(self, didOutput: sampleBuffer)
                            }
                        }
                    }
                }
            }
        default:
            break
        }
    }

    public func append(_ audioBuffer: AVAudioBuffer, when: AVAudioTime) {
        switch audioBuffer {
        case let audioBuffer as AVAudioCompressedBuffer:
            // 只有推流中且輸出佇列仍開啟才送。音訊不因壅塞丟棄（見 backpressureSignal）。
            guard readyState == .publishing, outputQueue.isOpen else { return }
            // 與 video 相同規則：sequence header 必須在時間戳推進前送出，type-0
            // header 才帶得到前一顆 frame 的 wire 位置。
            guard prepareAudioHeader(audioBuffer.format) else { return }
            encodingTracker.record(audio: audioBuffer)
            // 保留音訊來源時間，不把較晚完成的舊內容重標到影片位置。
            let computedPacketDuration = audioBuffer.packetDuration
            if computedPacketDuration == nil, !warnedNilPacketDuration {
                // packetDuration 異常（sampleRate<=0）：記錄一次，並用 fallback 維持
                // wire 依封包 duration 前進，而非退回 source-time cadence。
                warnedNilPacketDuration = true
                Task { await connection?.log(.warn, "audio: packetDuration nil (sampleRate=\(audioBuffer.format.sampleRate)), using fallback AAC duration") }
            }
            if let computedPacketDuration {
                lastAudioPacketDuration = computedPacketDuration
            }
            // 防禦：packetDuration nil → 用上次有效值；仍無 → 用標稱 AAC 1024/rate
            // （rate 未知時 48000）。wire 永不退回 source-time（那是斷續音來源）。
            let preferredDelta = computedPacketDuration
                ?? lastAudioPacketDuration
                ?? 1024.0 / (audioBuffer.format.sampleRate > 0 ? audioBuffer.format.sampleRate : 48000)
            let timedelta = audioTimestamp.update(when, source: "audio", allowJump: true, preferredDelta: preferredDelta, originalSeconds: when.seconds)
            guard let message = RTMPAudioMessage(streamId: id, timestamp: timedelta, audioBuffer: audioBuffer) else {
                Task { await connection?.log(.debug, "append(audio): RTMPAudioMessage creation failed") }
                return
            }
            let accepted = doOutput(.one, chunkStreamId: .audio, message: message)
            encodingTracker.recordTiming(video: false, pts: when.seconds, dts: nil,
                generatedDTS: audioTimestamp.cumulativeTime, preferredDuration: preferredDelta,
                accepted: accepted)
            if accepted {
                if !firstAudioQueued {
                    firstAudioQueued = true
                    logStartup("FirstAudioQueued", "pts=\(when.seconds) bytes=\(message.payload.count)")
                }
                audioSentFrames += 1
                audioSentBytes += message.payload.count
            }
        default:
            let isPCM = audioBuffer is AVAudioPCMBuffer
            // Network congestion (full stall): drop the raw buffer BEFORE the
            // audio encoder so no new compressed messages are produced.
            if backpressureSignal?.shouldDropAudioFrame() == true {
                if isPCM {
                    audioInputFrames += 1
                }
                return
            }
            outgoing.append(audioBuffer, when: when)
            if isPCM {
                audioInputFrames += 1
                if audioSampleAccess {
                    outputs.forEach { $0.stream(self, didOutput: audioBuffer, when: when) }
                }
            }
        }
    }

    /// Restarts RTMP video publishing internals after an external source pause
    /// or platform resume. This reconnects the publish tasks to the new codec
    /// output stream; using `setVideoSettings(videoSettings)` with unchanged
    /// values is intentionally not a recovery mechanism.
    public func restartVideoEncoding(reason: String = "manual recovery") async {
        guard readyState == .publishing else {
            await connection?.log(.warn, "restartVideoEncoding skipped", detail: "readyState=\(readyState) reason=\(reason)")
            return
        }
        let now = Date()
        let elapsed = now.timeIntervalSince(lastExternalVideoEncodingRestartAt)
        guard Self.externalEncodingRestartCooldown <= elapsed else {
            await connection?.log(.warn, "restartVideoEncoding throttled", detail: "elapsed=\(String(format: "%.2f", elapsed))s cooldown=\(Self.externalEncodingRestartCooldown)s reason=\(reason)")
            return
        }
        lastExternalVideoEncodingRestartAt = now
        await restartVideoPipeline(reason: reason)
    }

    /// Restarts RTMP audio publishing internals after an external source pause
    /// or platform resume.
    public func restartAudioEncoding(reason: String = "manual recovery") async {
        guard readyState == .publishing else {
            await connection?.log(.warn, "restartAudioEncoding skipped", detail: "readyState=\(readyState) reason=\(reason)")
            return
        }
        let now = Date()
        let elapsed = now.timeIntervalSince(lastExternalAudioEncodingRestartAt)
        guard Self.externalEncodingRestartCooldown <= elapsed else {
            await connection?.log(.warn, "restartAudioEncoding throttled", detail: "elapsed=\(String(format: "%.2f", elapsed))s cooldown=\(Self.externalEncodingRestartCooldown)s reason=\(reason)")
            return
        }
        lastExternalAudioEncodingRestartAt = now
        await restartAudioPipeline(reason: reason)
    }

    /// 第一筆編碼來源的起始差；不同軌各自歸零會抹除此差，尚非共同時間原點。
    private var sourceStartOffsetDescription: String {
        guard let video = videoTimestamp.diagnostics.firstSourceSeconds,
              let audio = audioTimestamp.diagnostics.firstSourceSeconds else { return "unknown" }
        return String(format: "%.6f", video - audio)
    }

    /// 固定大小的偏移診斷，不依另一軌輸出時間重標媒體，也不做自動補償。
    private var relativeOffsetErrorDescription: String {
        guard let error = videoTimestamp.diagnostics.relativeOffsetError(comparedTo: audioTimestamp.diagnostics) else {
            return "unknown"
        }
        return String(format: "%.6f", error)
    }

    public func dispatch(_ event: NetworkMonitorEvent) async {
        switch event {
        case .reset:
            if pendingPublish != nil {
                abortPublish(Error.connectionLost(nil))
            } else {
                // 舊連線的 close/play 回覆不會再來，不讓它阻擋下一次 publish。
                continuation?.resume(throwing: Error.connectionLost(nil))
                continuation = nil
            }
            audioHeaders = .init()
            // 連線重置（斷線/重連）：停掉三段管線並重設狀態，等 startReconnection
            // 之後重新 publish。
            stopPublishTasks()
            stopOutputConsumer()
            outgoing.stopRunning()
            id = RTMPStream.defaultID
            readyState = .idle
            // 新連線重建 wire 時間；同連線 codec restart 不走此處。
            audioTimestamp = .init()
            videoTimestamp = .init()
            audioFormat = nil
            videoFormat = nil
            waitingForVideoKeyFrame = true
            videoInputFrames = 0
            videoStallCount = 0
            videoSourceStallCount = 0
            audioInputFrames = 0
            audioStallCount = 0
            hasSentVideoFrame = false
            hasSentMetadata = false
            metadataIncludesVideo = false
            lastStatusVideoInputPTSSeconds = -1
            lastStatusVideoOutputPTSSeconds = -1
            lastStatusAudioOutputPTSSeconds = -1
        case .status(let report):
            let now = Date()
            let interval = now.timeIntervalSince(lastStatusTime)
            lastStatusTime = now
            // PTS-based liveness: for variable-frame-rate sources (ReplyKIT
            // screen capture) frame COUNT legitimately drops when the picture
            // is static — 0 frames per second is NORMAL, not a stall. The
            // correct signal is whether the PTS of delivered frames advances.
            let inputPTS = lastVideoInputPTSSeconds
            let inputPTSAdvanced = 0 <= lastStatusVideoInputPTSSeconds && lastStatusVideoInputPTSSeconds < inputPTS
            let outputPTSAdvanced = lastStatusVideoOutputPTSSeconds < videoTimestamp.updatedAt
            // 偵測輸出時間戳倒退（「包亂序」的候選訊號）。
            if 0 <= lastStatusVideoOutputPTSSeconds, videoTimestamp.updatedAt < lastStatusVideoOutputPTSSeconds {
                videoOutputPTSRegressions += 1
            }
            lastStatusVideoInputPTSSeconds = inputPTS
            lastStatusVideoOutputPTSSeconds = videoTimestamp.updatedAt
            if interval > 1.5 {
                await connection?.log(.warn, "publish status gap", detail: "interval=\(interval) videoInputFrames=\(videoInputFrames) frameCount=\(frameCount) inputPTS=\(inputPTS)")
            }
            if audioSentFrames > 0 || audioInputFrames > 0 || videoSentBytes > 0 || videoInputFrames > 0 {
                // 相容舊日誌欄位：這是演算法的 updatedAt，非原始來源或累計 wire。
                // 最近影音樣本不是同一取樣時刻，avOffset 不可直接解讀為口型偏移。
                let videoPTS = videoTimestamp.updatedAt
                let audioPTS = audioTimestamp.updatedAt
                if 0 <= lastStatusAudioOutputPTSSeconds, audioPTS < lastStatusAudioOutputPTSSeconds {
                    audioOutputPTSRegressions += 1
                }
                lastStatusAudioOutputPTSSeconds = audioPTS
                let avOffset = videoPTS - audioPTS
                // 差值仍供觀測；不同時間交付的兩個樣本不能用來判斷口型同步。
                // 節流：每 30 個 .status（≈30s）印一筆。計數器在每次 status 結尾
                // 重置，所以印的是「最後 1 秒」的快照——足以監測 avOffset/速率。
                publishThroughputLogCount += 1
                if publishThroughputLogCount % 30 == 0 {
                    await connection?.log(.debug, "publish timeline",
                        detail: "schema=2 generation=\(publishGeneration) alignment=audioRebase origins=perTrackFirstSample units=seconds clockComparison=unverified contentSync=notMeasured relativeOffsetError=\(relativeOffsetErrorDescription) sourceStartOffset=\(sourceStartOffsetDescription) generatedAVOffset=\(videoTimestamp.cumulativeTime - audioTimestamp.cumulativeTime) videoCompensation=\(videoTimestamp.diagnostics.clampCount) audioResyncs=\(audioTimestamp.diagnostics.sourceRebases) video{\(videoTimestamp.diagnostics.logDescription)} audio{\(audioTimestamp.diagnostics.logDescription)}")
                    await connection?.log(.debug, "publish media timing",
                        detail: "schema=1 generation=\(publishGeneration) boundary=messageQueue units=seconds \(encodingTracker.timingLogDescription)")
                    await connection?.log(.debug, "publish throughput",
                        detail: "audioInputFrames=\(audioInputFrames) audioFrames=\(audioSentFrames) audioBytes=\(audioSentBytes) videoInputFrames=\(videoInputFrames) videoFrames=\(frameCount) videoBytes=\(videoSentBytes) videoPTS=\(String(format: "%.3f", videoPTS))s audioPTS=\(String(format: "%.3f", audioPTS))s avOffset=\(String(format: "%.3f", avOffset))s outputPTSAdvanced=\(outputPTSAdvanced) ptsRegress{v=\(videoOutputPTSRegressions),a=\(audioOutputPTSRegressions)}")
                }
            }
            if videoInputFrames > Int(frameCount) * 2, videoInputFrames > 10 {
                await connection?.log(.warn, "publish frame loss",
                    detail: "videoInputFrames=\(videoInputFrames) >> videoFrames=\(frameCount) queueBytes=\(report.currentQueueBytesOut)")
            }
            var restartedVideoPipeline = false
            if backpressureSignal?.isStalling == true {
                // Network stall: encoder production is deliberately halted until
                // the socket queue drains. Reset the stall counters so the
                // detector doesn't mistake it for a broken pipeline and restart
                // (which would cause another visible freeze).
                videoSourceStallCount = 0
                videoStallCount = 0
                audioStallCount = 0
            } else if readyState == .publishing && videoFormat != nil && !hasSentVideoFrame && audioSentFrames > 0 {
                videoStallCount += 1
                if 2 == videoStallCount {
                    await connection?.log(.warn, "video startup stalled, will restart pipeline", detail: "stallCount=\(videoStallCount) audioFrames=\(audioSentFrames)")
                }
                if 3 <= videoStallCount {
                    await restartVideoPipeline(reason: "video sequence header sent but no coded video frames reached RTMP")
                    restartedVideoPipeline = true
                }
            } else if readyState == .publishing && !inputPTSAdvanced && audioInputFrames > 0 {
                // Video source produced no new PTS while audio kept flowing.
                // For a VFR source (static screen) this is normal and must NOT
                // restart the pipeline. Only log; the encoder keeps running so
                // the moment the source resumes, frames flow again without a
                // session rebuild.
                videoSourceStallCount += 1
                if videoSourceStallCount == 3 {
                    await connection?.log(.warn, "video source idle", detail: "no new PTS, audioInputFrames=\(audioInputFrames) (static screen is normal)")
                }
            } else if readyState == .publishing && inputPTSAdvanced {
                // Source resumed producing — no restart needed, just reset.
                videoSourceStallCount = 0
            } else if readyState != .publishing {
                videoSourceStallCount = 0
            }
            if !restartedVideoPipeline && readyState == .publishing && inputPTSAdvanced && !outputPTSAdvanced {
                // True encoder stall: input PTS advanced (frames are flowing
                // into the encoder) but no encoded output emerged. Restart.
                videoStallCount += 1
                if 2 == videoStallCount {
                    await connection?.log(.warn, "video stall detected, will restart pipeline", detail: "stallCount=\(videoStallCount) inputPTSAdvanced=\(inputPTSAdvanced) outputPTSAdvanced=\(outputPTSAdvanced)")
                }
                if 3 <= videoStallCount {
                    await restartVideoPipeline(reason: "encoded video stalled while input PTS is advancing")
                    // resets both audioStallCount and videoStallCount
                }
            } else if !restartedVideoPipeline, readyState == .publishing, audioInputFrames > 0, audioSentFrames == 0 {
                audioStallCount += 1
                if audioStallCount == 2 {
                    await connection?.log(.warn, "audio stall detected, will restart pipeline", detail: "stallCount=\(audioStallCount) audioInputFrames=\(audioInputFrames)")
                }
                if 3 <= audioStallCount {
                    await restartAudioPipeline(reason: "audio input active (\(audioInputFrames) frames) but no compressed output")
                }
            } else {
                videoStallCount = 0
                audioStallCount = 0
            }
            audioSentFrames = 0
            audioSentBytes = 0
            audioInputFrames = 0
            videoInputFrames = 0
            videoSentBytes = 0
        default:
            break
        }
        await bitRateStrategy?.adjustBitrate(event, stream: self)
        currentFPS = frameCount
        frameCount = 0
        info.update()
    }

    /// 恢復原發布；無發布工作可略過，其餘錯誤向外傳遞，避免誤報重連成功。
    func resumePublishing() async throws {
        guard let name = lastPublishName else { return }
        guard readyState == .idle else { throw Error.invalidState }
        guard await connection?.connected == true else { throw Error.connectionLost(nil) }
        _ = try await publish(name, type: lastPublishType)
    }

    private func restartVideoPipeline(reason: String) async {
        await restartPipeline(reason: reason, video: true)
    }

    private func restartAudioPipeline(reason: String) async {
        await restartPipeline(reason: reason, video: false)
    }

    private func restartPipeline(reason: String, video: Bool) async {
        let generation = publishGeneration
        guard readyState == .publishing, await connection?.connected == true else { return }
        guard rebuildPipeline(ifCurrent: generation) else { return }
        await connection?.log(.warn, video ? "Restarted video pipeline" : "Restarted audio pipeline", detail: reason)
    }

    /// 舊監測工作可能在等待連線狀態時遇到停止或重連。核對後同步重建兩個 Codec。
    @discardableResult
    func rebuildPipeline(ifCurrent generation: UInt64) -> Bool {
        guard generation == publishGeneration, !Task.isCancelled, readyState == .publishing,
              outputQueue.isOpen, publishTask != nil else { return false }
        stopPublishTasks()
        outgoing.stopRunning()
        // 同一個 RTMP stream 保留已入列的音訊標頭。重新發布則從未送出開始。
        startOutgoing(confirmed: false)
        startPublishTasks()
        hasSentVideoFrame = false
        videoStallCount = 0
        audioStallCount = 0
        videoSourceStallCount = 0
        return true
    }
}

extension RTMPStream: MediaMixerOutput {
    // MARK: MediaMixerOutput
    public func mixer(_ mixer: MediaMixer, didReceiveAudioSessionEvent message: String) async {
        await connection?.log(.info, "Audio session event", detail: message)
    }

    public func selectTrack(_ id: UInt8?, mediaType: CMFormatDescription.MediaType) {
        switch mediaType {
        case .audio:
            audioTrackId = id
        case .video:
            videoTrackId = id
        default:
            break
        }
    }

    nonisolated public func mixer(_ mixer: MediaMixer, didOutput sampleBuffer: CMSampleBuffer) {
        inflowLock.lock()
        _videoInputFrames += 1
        if sampleBuffer.formatDescription?.isCompressed == false {
            _lastVideoInputPTSSeconds = sampleBuffer.presentationTimeStamp.seconds
        }
        let outputs = self.outputs
        let sampleAccess = _videoSampleAccess
        // Only uncompressed (raw) frames can be shed pre-encode; compressed
        // frames are already encoded and dropping them would break the stream.
        let isUncompressed = sampleBuffer.formatDescription?.isCompressed == false
        let dropForBackpressure = isUncompressed && backpressureSignal?.shouldDropVideoFrame() == true
        inflowLock.unlock()
        // Network congestion: drop the raw frame BEFORE the encoder so the
        // encoded stream stays intact (only the frame rate dips temporarily).
        mixerOutputBridge.recordVideo(mixer, dropped: dropForBackpressure, pts: sampleBuffer.presentationTimeStamp.seconds)
        if !dropForBackpressure {
            outgoing.append(sampleBuffer)
        }
        if isUncompressed {
            for output in outputs {
                if sampleAccess || output is View {
                    output.stream(self, didOutput: sampleBuffer)
                }
            }
        }
    }

    nonisolated public func mixer(_ mixer: MediaMixer, didOutput buffer: AVAudioPCMBuffer, when: AVAudioTime) {
        mixerOutputBridge.yieldAudio(buffer, when: when)
    }
}

private extension AVAudioCompressedBuffer {
    /// 整個壓縮 buffer 的媒體長度（秒），包含所有 packet；取樣率無效時為 nil。
    /// 優先依固定幀長、packet description 或 ASBD 計算，未知格式使用標稱後備值。
    /// 此值供 preferredDelta 使用，並非實測內容延遲；呼叫端仍處理 nil 後備。
    var packetDuration: TimeInterval? {
        let sampleRate = format.sampleRate
        guard sampleRate > 0 else {
            return nil
        }
        let packetCount = max(Int(self.packetCount), 1)
        let asbd = format.streamDescription.pointee
        if let fixedFramesPerPacket = asbd.fixedFramesPerPacket {
            return TimeInterval(fixedFramesPerPacket * UInt32(packetCount)) / sampleRate
        }
        if let packetDescriptions {
            var frames: UInt32 = 0
            for index in 0..<packetCount {
                let packetFrames = packetDescriptions[index].mVariableFramesInPacket
                guard packetFrames > 0 else {
                    frames = 0
                    break
                }
                frames += packetFrames
            }
            if frames > 0, sampleRate > 0 {
                return TimeInterval(frames) / sampleRate
            }
        }
        if asbd.mFramesPerPacket > 0, sampleRate > 0 {
            return TimeInterval(asbd.mFramesPerPacket * UInt32(packetCount)) / sampleRate
        }
        let nominalFramesPerPacket: UInt32
        switch asbd.mFormatID {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2:
            nominalFramesPerPacket = 1024
        case kAudioFormatOpus:
            nominalFramesPerPacket = 960
        default:
            nominalFramesPerPacket = 1024
        }
        return TimeInterval(nominalFramesPerPacket * UInt32(packetCount)) / sampleRate
    }
}

private extension AudioStreamBasicDescription {
    var fixedFramesPerPacket: UInt32? {
        switch mFormatID {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2:
            return mFramesPerPacket > 0 ? mFramesPerPacket : 1024
        case kAudioFormatOpus:
            return mFramesPerPacket > 0 ? mFramesPerPacket : 960
        default:
            return nil
        }
    }
}


