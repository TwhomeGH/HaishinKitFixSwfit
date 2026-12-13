import AVFoundation
import CoreAudio
import Foundation

final class AudioMixerByMultiTrack: AudioMixer, @unchecked Sendable {
    private static let defaultSampleTime: AVAudioFramePosition = 0

    // 專用 serial queue：所有音訊處理（append→convert→mix→AudioUnitRender）
    // 都排到這裡執行，MediaMixer actor 的 append 立即返回。convert 迴圈與
    // AudioUnitRender 不再佔用 MediaMixer actor，video 與 audio 在 actor 上
    // 互不阻塞（治本：消除「audio convert 霸佔 actor → video 卡頓」的耦合）。
    private let workAudit = AudioWorkAudit()
    private var workAuditTimer: (any DispatchSourceTimer)?

    private let queue = DispatchQueue(label: "com.haishinkit.HaishinKit.AudioMixerByMultiTrack")

    weak var delegate: (any AudioMixerDelegate)?

    // settings 可能被 MediaMixer actor 讀寫，用 lock 保護；內部處理統一走
    // _settings（queue 上），對外 getter/setter 用 lock。
    private let lock = NSLock()
    private var _settings = AudioMixerSettings.default
    var settings: AudioMixerSettings {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _settings
        }
        set {
            lock.lock()
            let oldValue = _settings
            _settings = newValue
            let generation = workAudit.requestSettings(Self.auditSettings(newValue))
            lock.unlock()
            queue.async { [weak self] in
                guard let self else { return }
                self.applySettings(newValue, previous: oldValue)
                self.workAudit.appliedSettings(Self.auditSettings(newValue), generation: generation)
            }
        }
    }
    var inputFormats: [UInt8: AVAudioFormat] {
        lock.lock()
        defer { lock.unlock() }
        return tracks.compactMapValues { $0.inputFormat }
    }

    /// 純設定摘要，不宣稱 AEC 在目前音訊路由已實際啟用。
    private static func auditSettings(_ settings: AudioMixerSettings) -> String {
        "mainTrack=\(settings.mainTrack),outputFormatTrack=\(settings.resolvedOutputFormatTrack),aec=\(settings.isEchoCancellationEnabled),reference=\(settings.echoCancellationReferenceTrack)"
    }

    /// 在音訊 queue 套用設定並重建需要更新的格式。
    private func applySettings(_ newValue: AudioMixerSettings, previous: AudioMixerSettings) {
        if newValue.isEchoCancellationEnabled != previous.isEchoCancellationEnabled
            || newValue.echoCancellationReferenceTrack != previous.echoCancellationReferenceTrack {
            echoCancelers.forEach { $0.reset() }
        }
        if newValue.invalidateOutputFormat(previous) {
            // 先採用明確的輸出取樣率／聲道數；這條路徑不需要任何來源軌
            // 先送資料，能讓 mic-only 或 app 完全沒有 sample 時仍建立 mixer。
            if let explicit = newValue.makeExplicitOutputFormat() {
                outputFormat = explicit
            } else if let format = tracks[newValue.resolvedOutputFormatTrack]?.inputFormat?.formatDescription {
                outputFormat = newValue.makeOutputFormat(format)
            } else if let inSourceFormat {
                outputFormat = newValue.makeOutputFormat(inSourceFormat)
            }
        }
        for (id, trackSettings) in newValue.tracks {
            tracks[id]?.settings = trackSettings
            try? mixerNode?.update(volume: trackSettings.volume, bus: id, scope: .input)
        }
        // 只有 mainTrack 改變或目前時鐘軌已不存在時才重設；音量更新不應
        // 把 fallback 時鐘踢回已停止的 main track。main track 尚未建立時
        // 直接選第一個存在的軌，避免只有 App 軌卻把時鐘留在缺席的 mic。
        if newValue.mainTrack != previous.mainTrack
            || !newValue.tracks.keys.contains(activeClockTrack) {
            let fallback = newValue.tracks.keys.sorted().first
            activeClockTrack = newValue.tracks.keys.contains(newValue.mainTrack)
                ? newValue.mainTrack
                : (fallback ?? newValue.mainTrack)
        }
    }

    private(set) var outputFormat: AVAudioFormat? {
        didSet {
            guard let outputFormat, outputFormat != oldValue else {
                return
            }
            for id in tracks.keys {
                buffers[id] = .init(outputFormat)
                tracks[id] = .init(id: id, outputFormat: outputFormat)
                tracks[id]?.delegate = self
            }
            echoCancelers = (0..<Int(outputFormat.channelCount)).map { _ in AudioEchoCanceler() }
            echoScratchBuffer = .init(pcmFormat: outputFormat, frameCapacity: kAudioMixerTrack_frameCapacity)
        }
    }
    private var inSourceFormat: CMFormatDescription? {
        didSet {
            guard inSourceFormat != oldValue else {
                return
            }
            outputFormat = _settings.makeOutputFormat(inSourceFormat)
        }
    }
    private var tracks: [UInt8: AudioMixerTrack<AudioMixerByMultiTrack>] = [:] {
        didSet {
            tryToSetupAudioNodes()
        }
    }
    private var anchor: AVAudioTime?
    private var buffers: [UInt8: AudioRingBuffer] = [:] {
        didSet {
            if logger.isEnabledFor(level: .trace) {
                logger.trace(buffers)
            }
        }
    }
    private var mixerNode: MixerNode?
    private var sampleTime: AVAudioFramePosition = AudioMixerByMultiTrack.defaultSampleTime
    private var outputNode: OutputNode?
    // 累計混合輸出區塊數（AHealth 診斷用）。
    private var mixerOutputFrames = 0
    // 播放頭已在前方而略過的區塊／樣本數；先前靜默 return，無法察覺倒退後掉音。
    private var advanceSkippedBlocks = 0
    private var advanceSkippedFrames = 0
    // 混音時鐘擁有權切換次數；切換會改變輸出時間原點，需可觀測。
    private var clockSwitchCount = 0
    // 新時鐘位置在播放頭後方而拒絕倒退的次數；避免重混已輸出的音訊。
    private var clockRewindPrevented = 0
    // 最近一次 setup／render 失敗原因（診斷用）。錯誤原本會被 AudioCaptureUnit 吞掉，
    // 這裡保留以便透過 AudioPipelineDiagnostics 顯示在 host 端日誌。
    private var lastError: String?
    private var setupStage = "init"
    // 最近一次混合輸出的 per-channel RMS（AHealth 診斷用）。
    private var outputChannelRMS: [Float] = []
    // 診斷快照快取：由 queue 上的 append/mix 更新；讀取端只上鎖不排隊，
    // 不會阻塞 MediaMixer actor（#5 修正）。
    private let diagnosticsLock = NSLock()
    private var diagnosticsCache = AudioPipelineDiagnostics.empty
    // 各軌最近一次輸出的「幀結束位置」（when.sampleTime + frameLength）。
    // 用於 main 軌靜默時由其他軌推進混音時間軸。
    private var lastOutputPosition: [UInt8: Int64] = [:]
    // 各軌最近一次輸出的 wall-clock 時間，用於判斷 main track 是否已停止送資料。
    private var lastOutputUptime: [UInt8: TimeInterval] = [:]
    private let mainTrackInactivityThreshold: TimeInterval = 0.25
    // 目前實際驅動混音時鐘的軌。正常是 _settings.mainTrack；main 停止時
    // 只切換一次，不會每一幀用新 PTS 重覆覆寫播放頭。
    private var activeClockTrack: UInt8 = 0
    // 物理回音消除（NLMS AEC）：以 echoCancellationReferenceTrack（App 軌）為
    // reference、非 reference 軌（mic）為 target，混音前對 mic 幀相消（喇叭外放
    // 被 mic 收音造成的雙重重疊）。每 channel 一個 canceler；僅在 serial queue 上使用。
    private var echoCancelers: [AudioEchoCanceler] = []
    private var echoScratchBuffer: AVAudioPCMBuffer?
    // 路由感知：物理回音只在 App 聲音從「喇叭/外部輸出」外放時存在。耳機/聽筒
    // 路由 → 聲音在耳內、mic 收不到 → 自動停用 AEC（省 CPU 且零 artifacts）。
    // 只在 serial queue 上讀寫；初始保守預設 true（有回音）。
    private var isEchoCancellationActive = true
    private var isRouteObservationRegistered = false
    private let routeObserver: any AudioEchoRouteObserving

    private let inputRenderCallback: AURenderCallback = { (inRefCon: UnsafeMutableRawPointer, _: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _: UnsafePointer<AudioTimeStamp>, inBusNumber: UInt32, inNumberFrames: UInt32, ioData: UnsafeMutablePointer<AudioBufferList>?) in
        let audioMixer = Unmanaged<AudioMixerByMultiTrack>.fromOpaque(inRefCon).takeUnretainedValue()
        let status = audioMixer.render(UInt8(inBusNumber), inNumberFrames: inNumberFrames, ioData: ioData)
        guard status == noErr else {
            audioMixer.delegate?.audioMixer(audioMixer, errorOccurred: .unableToProvideInputData)
            return noErr
        }
        return status
    }

    init(routeObserver: any AudioEchoRouteObserving = PlatformAudioEchoRouteObserver()) {
        self.routeObserver = routeObserver
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.haishinkit.audio.audit", qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        let audit = workAudit
        timer.setEventHandler {
            if let report = audit.report() { logger.info("[AudioWorkAudit] \(report)") }
        }
        workAuditTimer = timer
        timer.activate()
    }

    deinit {
        workAuditTimer?.cancel()
        if let report = workAudit.report(force: true) { logger.info("[AudioWorkAudit] lifecycle=release \(report)") }
        routeObserver.stop()
        if let mixerNode = mixerNode {
            AudioOutputUnitStop(mixerNode.audioUnit)
        }
        if let outputNode = outputNode {
            AudioOutputUnitStop(outputNode.audioUnit)
        }
    }

    func append(_ track: UInt8, buffer: CMSampleBuffer) {
        let ticket = workAudit.enqueue(duration: buffer.duration.seconds)
        queue.async { [weak self] in
            guard let self else { return }
            self.workAudit.begin(ticket)
            defer { self.workAudit.finish() }
            if self.outputFormat == nil || self._settings.resolvedOutputFormatTrack == track {
                self.inSourceFormat = buffer.formatDescription
            }
            self.track(for: track)?.append(buffer)
            self.refreshDiagnosticsCache()
        }
    }

    func append(_ track: UInt8, buffer: AVAudioPCMBuffer, when: AVAudioTime) {
        let ticket = workAudit.enqueue(duration: Double(buffer.frameLength) / buffer.format.sampleRate)
        queue.async { [weak self] in
            guard let self else { return }
            self.workAudit.begin(ticket)
            defer { self.workAudit.finish() }
            if self.outputFormat == nil || self._settings.resolvedOutputFormatTrack == track {
                self.inSourceFormat = buffer.format.formatDescription
            }
            self.track(for: track)?.append(buffer, when: when)
            self.refreshDiagnosticsCache()
        }
    }

    /// 在 mixer queue 上重建診斷快取（與 append/align/resample 同序列）。
    private func refreshDiagnosticsCache() {
        let snapshot = AudioPipelineDiagnostics(
            tracks: tracks.values.sorted { $0.id < $1.id }.map { $0.diagnosticsSnapshot },
            mixerOutputFrames: mixerOutputFrames,
            mixerReady: mixerNode != nil && outputNode != nil,
            lastError: lastError,
            outputChannels: Int(outputFormat?.channelCount ?? 0),
            outputChannelRMS: outputChannelRMS,
            advanceSkippedBlocks: advanceSkippedBlocks,
            advanceSkippedFrames: advanceSkippedFrames,
            clockSwitchCount: clockSwitchCount,
            clockRewindPrevented: clockRewindPrevented
        )
        diagnosticsLock.lock()
        diagnosticsCache = snapshot
        diagnosticsLock.unlock()
    }

    /// 累計音訊管線診斷快照（供 host telemetry 取樣）。只上鎖讀快取，
    /// 不 `queue.sync`，因此不會阻塞 MediaMixer actor。
    func diagnosticsSnapshot() -> AudioPipelineDiagnostics {
        diagnosticsLock.lock()
        defer { diagnosticsLock.unlock() }
        return diagnosticsCache
    }

    private func tryToSetupAudioNodes() {
        do {
            try setupAudioNodes()
        } catch {
            lastError = "setup[\(setupStage)]: \(error)"
            logger.error(error)
            delegate?.audioMixer(self, errorOccurred: .failedToMix(error: error))
        }
    }

        private func setupAudioNodes() throws {
        if let mixerNode {
            AudioOutputUnitStop(mixerNode.audioUnit)
        }
        if let outputNode {
            AudioOutputUnitStop(outputNode.audioUnit)
        }
        mixerNode = nil
        outputNode = nil
        guard let outputFormat else {
            return
        }
        sampleTime = Self.defaultSampleTime
        anchor = nil
        lastOutputPosition.removeAll()
        lastOutputUptime.removeAll()
        activeClockTrack = tracks.keys.contains(_settings.mainTrack)
            ? _settings.mainTrack
            : (tracks.keys.sorted().first ?? _settings.mainTrack)
        setupStage = "mixer.init"
        let mixerNode = try MixerNode(format: outputFormat)
        setupStage = "mixer.updateBusCount"
        try mixerNode.update(busCount: tracks.count, scope: .input)
        setupStage = "mixer.busCount"
        let busCount = try mixerNode.busCount(scope: .input)
        for index in 0..<busCount {
            setupStage = "mixer.disableBus(\(index))"
            try mixerNode.enable(bus: UInt8(index), scope: .input, isEnabled: false)
        }
        for (bus, track) in tracks {
            setupStage = "mixer.enableBus(\(bus))"
            try mixerNode.enable(bus: bus, scope: .input, isEnabled: true)
            setupStage = "mixer.inputFormat(\(bus))"
            try mixerNode.update(format: outputFormat, bus: bus, scope: .input)
            setupStage = "mixer.inputCallback(\(bus))"
            var callbackStruct = AURenderCallbackStruct(inputProc: inputRenderCallback,
                                                        inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            try mixerNode.update(inputCallback: &callbackStruct, bus: bus)
            setupStage = "mixer.inputVolume(\(bus))"
            try mixerNode.update(volume: track.settings.volume, bus: bus, scope: .input)
        }
        setupStage = "mixer.outputFormat"
        try mixerNode.update(format: outputFormat, bus: 0, scope: .output)
        setupStage = "mixer.outputVolume"
        try mixerNode.update(volume: 1, bus: 0, scope: .output)
        setupStage = "output.init"
        let outputNode = try OutputNode(format: outputFormat)
        setupStage = "output.inputFormat"
        try outputNode.update(format: outputFormat, bus: 0, scope: .input)
        setupStage = "output.outputFormat"
        try outputNode.update(format: outputFormat, bus: 0, scope: .output)
        setupStage = "mixer.connect"
        try mixerNode.connect(to: outputNode)
        setupStage = "mixer.initialize"
        try mixerNode.initializeAudioUnit()
        setupStage = "output.initialize"
        try outputNode.initializeAudioUnit()
        self.mixerNode = mixerNode
        self.outputNode = outputNode
        setupStage = "done"
        registerRouteObservation()
        if logger.isEnabledFor(level: .info) {
            logger.info("mixerAudioUnit: \(mixerNode)")
        }
    }

    /// 註冊音訊路由變化觀察：耳機拔插/藍牙連線等切換會改變「物理回音是否存在」，
    /// 動態啟停 AEC。串流中途拔插耳機也能即時反應。
    private func registerRouteObservation() {
        if isRouteObservationRegistered {
            return  // 已註冊，避免重複
        }
        isRouteObservationRegistered = true
        isEchoCancellationActive = routeObserver.hasEchoPath
        routeObserver.start { [weak self] hasEchoPath in
            guard let self else {
                return
            }
            self.queue.async {
                let wasActive = self.isEchoCancellationActive
                self.isEchoCancellationActive = hasEchoPath
                if hasEchoPath && !wasActive {
                    // 路由切回喇叭：聲學路徑可能已變，重收斂（濾波器重設 + 淡入）。
                    self.echoCancelers.forEach { $0.reset() }
                }
            }
        }
    }

    private func render(_ track: UInt8, inNumberFrames: UInt32, ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let buffer = buffers[track] else {
            return noErr
        }
        // 跨軌對齊（ReplayKit .audioApp / .audioMic）：兩軌的 `when.sampleTime`
        // 都是來源端 PTS 派生、共用同一來源時鐘，混音時非 main track 要以 main
        // track 的 sampleTime 對齊；否則「先到先混」會把兩軌的起始相位差與
        // 積壓以錯誤的相對位置混入 → 回音/撕裂。main track 是時鐘本身，不可
        // 對齊（對齊它會吃掉其內部來源 gap 的 silence 推進）。
        // 註：`buffers[track]` 是用 outputFormat 建的，其 sampleTime 與 mixer 的
        // sampleTime 同為 output 取樣率單位，可直接比較（無單位不一致問題）。
        // align 只作用在非時鐘軌；fallback 接手時，時鐘軌自己不可再被
        // 對齊到舊 main 的播放頭，否則它的新 PTS 會被當成過期資料丟棄。
        if track != activeClockTrack {
            buffer.align(to: sampleTime)
        }
        if buffer.counts == 0 {
            guard let bufferList = UnsafeMutableAudioBufferListPointer(ioData) else {
                return noErr
            }
            for i in 0..<bufferList.count {
                memset(bufferList[i].mData, 0, Int(bufferList[i].mDataByteSize))
            }
            return noErr
        }
        return buffer.render(inNumberFrames, ioData: ioData)
    }

    private func mix(numberOfFrames: AVAudioFrameCount) {
        guard let outputNode else {
            return
        }
        let before = sampleTime
        var renderFailure: String?
        defer { workAudit.rendered(failed: renderFailure != nil, progressed: sampleTime > before, error: renderFailure) }
        do {
            let buffer = try outputNode.render(numberOfFrames: numberOfFrames, sampleTime: sampleTime)
            mixerOutputFrames += 1
            outputChannelRMS = Self.channelRMS(buffer)
            refreshDiagnosticsCache()
            let time = AVAudioTime(sampleTime: sampleTime, atRate: outputNode.format.sampleRate)
            if let anchor {
                let when = time.extrapolateTime(fromAnchor: anchor) ?? time
                delegate?.audioMixer(self, didOutput: buffer.muted(settings.isMuted), when: when)
                sampleTime += Int64(numberOfFrames)
            }
        } catch {
            renderFailure = String(describing: error)
            lastError = "render: \(error)"
            delegate?.audioMixer(self, errorOccurred: .failedToMix(error: error))
        }
    }

    /// 計算每個輸出聲道的 RMS（診斷用）。支援 interleaved / non-interleaved 與
    /// Int16 / Float32；供 AHealth 判斷左右聲道是否有聲音、是否被 downmix 成 mono。
    /// internal 以便單元測試（見 Tests/Mixer/AudioStereoDownmixTests.swift）。
    static func channelRMS(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)
        guard channels > 0, frames > 0 else { return [] }
        var result = [Float](repeating: 0, count: channels)
        let isFloat = buffer.format.commonFormat == .pcmFormatFloat32
        let isInterleaved = buffer.format.isInterleaved
        let floatPtr = buffer.floatChannelData
        let int16Ptr = buffer.int16ChannelData
        for ch in 0..<channels {
            var sum: Double = 0
            for i in 0..<frames {
                let v: Double
                if isFloat, let floatPtr {
                    v = isInterleaved ? Double(floatPtr[0][i * channels + ch]) : Double(floatPtr[ch][i])
                } else if let int16Ptr {
                    v = (isInterleaved ? Double(int16Ptr[0][i * channels + ch]) : Double(int16Ptr[ch][i])) / 32768.0
                } else {
                    v = 0
                }
                sum += v * v
            }
            result[ch] = Float((sum / Double(frames)).squareRoot())
        }
        return result
    }

    private func track(for id: UInt8) -> AudioMixerTrack<AudioMixerByMultiTrack>? {
        if let track = tracks[id] {
            return track
        }
        guard let outputFormat else {
            return nil
        }
        let track = AudioMixerTrack<AudioMixerByMultiTrack>(id: id, outputFormat: outputFormat)
        track.delegate = self
        if let trackSettings = _settings.tracks[id] {
            track.settings = trackSettings
        }
        tracks[id] = track
        buffers[id] = .init(outputFormat)
        return track
    }
}

extension AudioMixerByMultiTrack: AudioMixerTrackDelegate {
    // MARK: AudioMixerTrackDelegate
    func track(_ track: AudioMixerTrack<AudioMixerByMultiTrack>, didOutput audioPCMBuffer: AVAudioPCMBuffer, when: AVAudioTime) {
        delegate?.audioMixer(self, track: track.id, didInput: audioPCMBuffer, when: when)
        let settings = _settings
        var bufferToAppend = audioPCMBuffer
        if settings.isEchoCancellationEnabled, isEchoCancellationActive, let echo = resolveEchoTracks(settings) {
            if track.id == echo.reference {
                // reference（App 軌）：逐 channel 餵入回音參考歷史。
                let channelCount = min(Int(audioPCMBuffer.format.channelCount), echoCancelers.count)
                for ch in 0..<channelCount {
                    echoCancelers[ch].pushReference(extractChannel(audioPCMBuffer, channel: ch), at: when.sampleTime)
                }
            } else if track.id == echo.target {
                // target（mic 軌）：先做回音消除再進混音 buffer。
                if let canceled = makeEchoCanceledBuffer(audioPCMBuffer, when: when) {
                    bufferToAppend = canceled
                }
            }
        }
        buffers[track.id]?.append(bufferToAppend, when: when)
        let previousOutputPosition = lastOutputPosition[track.id]
        lastOutputPosition[track.id] = when.sampleTime + Int64(audioPCMBuffer.frameLength)
        let now = ProcessInfo.processInfo.systemUptime
        lastOutputUptime[track.id] = now
        let previousClockTrack = activeClockTrack
        let configuredMain = settings.mainTrack
        let mainIsActive = isTrackActive(configuredMain, now: now)
        let clockTrackChanged: Bool
        if mainIsActive {
            // main 恢復輸出時，才把時鐘交回 main；這是一次性切換。
            clockTrackChanged = activeClockTrack != configuredMain
            if clockTrackChanged {
                activeClockTrack = configuredMain
            }
        } else if track.id != configuredMain,
                  activeClockTrack == configuredMain
                    || !isTrackActive(activeClockTrack, now: now) {
            // main 停止或目前接手軌也停止，才由這一軌接手；不要每幀改時鐘。
            clockTrackChanged = activeClockTrack != track.id
            if clockTrackChanged {
                activeClockTrack = track.id
            }
        } else {
            clockTrackChanged = false
        }
        if clockTrackChanged {
            clockSwitchCount += 1
        }
        let clockTrack = activeClockTrack
        // 來源端可能主動送新的 PTS（例如網路時鐘校正或 track 重建）。只有
        // 時鐘擁有者改變，或時鐘軌本身出現 >1 秒的不連續時才重設播放頭；
        // 正常連續幀不可反覆覆寫 sampleTime，否則兩軌混音會被切碎。
        let jumpThreshold = AudioTimelinePolicy.samples(
            forSeconds: AudioTimelinePolicy.resyncSeconds, rate: outputFormat?.sampleRate ?? 48_000)
        let timestampJumped = previousOutputPosition.map {
            abs(when.sampleTime - $0) > jumpThreshold
        } ?? false
        if clockTrackChanged || (track.id == clockTrack && timestampJumped) {
            let incoming = when.sampleTime
            if AudioClockRebase.shouldMove(current: sampleTime, incoming: incoming) {
                workAudit.clockChanged(from: previousClockTrack, to: clockTrack,
                    delta: incoming - sampleTime, reason: clockTrackChanged ? "ownerChanged" : "sourceJump")
                sampleTime = incoming
                anchor = when
            } else {
                clockRewindPrevented += 1
                workAudit.noteClockRewindPrevented(from: previousClockTrack, to: clockTrack,
                    current: sampleTime, incoming: incoming,
                    reason: clockTrackChanged ? "ownerChanged" : "sourceJump")
            }
        }
        if MixClockAdvance.shouldAdvance(
            track: track.id,
            mainTrack: clockTrack,
            mainLastOutputPosition: lastOutputPosition[clockTrack],
            position: when.sampleTime,
            mainIsActive: isTrackActive(clockTrack, now: now)
        ) {
            advanceMix(to: when, numberOfFrames: audioPCMBuffer.frameLength)
        }
    }

    /// 指定軌是否仍在輸出；移除或停止送資料超過門檻就視為 inactive。
    private func isTrackActive(_ id: UInt8, now: TimeInterval) -> Bool {
        guard tracks[id] != nil, let last = lastOutputUptime[id] else {
            return false
        }
        return now - last <= mainTrackInactivityThreshold
    }

    /// 推進混音時間軸到指定幀的位置，以區塊渲染（各軌由 align 對齊到正確位置）。
    /// 正常情形一幀一個區塊；長時間靜默後恢復會一次補齊（多為 silence，可接受）。
    private func advanceMix(to when: AVAudioTime, numberOfFrames: AVAudioFrameCount) {
        guard outputNode != nil else {
            return
        }
        let position = when.sampleTime
        let endPosition = position + Int64(numberOfFrames)
        if sampleTime == Self.defaultSampleTime {
            sampleTime = position
            anchor = when
        } else if anchor == nil {
            // sampleTime 已被其他路徑推進但沒有基準時，補上本次 when；
            // 否則 mix() 會因缺 anchor 而只 render、不交給 delegate。
            anchor = when
        }
        guard endPosition > sampleTime else {
            // 此幀位置已被其他軌渲染過；仍要記錄被略過的量，避免靜默丟棄。
            workAudit.skipped()
            advanceSkippedBlocks += 1
            advanceSkippedFrames += Int(min(max(0, sampleTime - endPosition), Int64(Int.max)))
            return
        }
        workAudit.catchup(frames: endPosition - sampleTime)
        while sampleTime < endPosition {
            let frames = AVAudioFrameCount(min(Int64(kAudioMixerTrack_frameCapacity), endPosition - sampleTime))
            mix(numberOfFrames: frames)
        }
    }

    /// 解析 AEC 的 (reference, target) 對：
    /// - reference：`echoCancellationReferenceTrack` 必須**顯式設定**（非
    ///   `UInt8.max`）並指向 app 音訊軌；未設定 → nil（AEC 停用）。不能自動
    ///   推導——兩軌的編號是呼叫端自訂的，自動猜測可能把 mic 誤當 reference。
    /// - target：兩軌情境下取「唯一非 reference 的軌」（mic）。**與 mainTrack
    ///   無關**——mainTrack 可能是 app 軌（混音時鐘），但 AEC target 永遠是
    ///   喇叭收音的那一軌。非兩軌（無法唯一判定）→ nil。
    private func resolveEchoTracks(_ settings: AudioMixerSettings) -> (reference: UInt8, target: UInt8)? {
        guard settings.echoCancellationReferenceTrack != UInt8.max else {
            return nil
        }
        let reference = settings.echoCancellationReferenceTrack
        let targets = tracks.keys.filter { $0 != reference }
        guard targets.count == 1, let target = targets.first else {
            return nil
        }
        return (reference, target)
    }

    func track(_ track: AudioMixerTrack<AudioMixerByMultiTrack>, errorOccurred error: AudioMixerError) {
        delegate?.audioMixer(self, errorOccurred: error)
    }
}

extension AudioMixerByMultiTrack {
    // MARK: 物理回音消除 helper

    /// 以 echoCanceler 逐 channel 消除 mic 幀的回音，寫入 scratch buffer 回傳；
    /// 任一前置條件不滿足時回傳 nil（呼叫端退回原幀）。
    private func makeEchoCanceledBuffer(_ buffer: AVAudioPCMBuffer, when: AVAudioTime) -> AVAudioPCMBuffer? {
        guard let scratch = echoScratchBuffer, Int(buffer.frameLength) <= scratch.frameCapacity, !echoCancelers.isEmpty else {
            return nil
        }
        scratch.frameLength = buffer.frameLength
        let channelCount = min(Int(buffer.format.channelCount), echoCancelers.count)
        for ch in 0..<channelCount {
            let channel = extractChannel(buffer, channel: ch)
            let canceled = echoCancelers[ch].process(channel, at: when.sampleTime)
            writeChannel(scratch, channel: ch, samples: canceled)
        }
        return scratch
    }

    /// 抽取指定 channel 的樣本為 [Float]（處理 int16/float32 × interleaved/non-interleaved）。
    private func extractChannel(_ buffer: AVAudioPCMBuffer, channel: Int) -> [Float] {
        let frames = Int(buffer.frameLength)
        var result = [Float](repeating: 0, count: frames)
        guard frames > 0, 0 <= channel, channel < Int(buffer.format.channelCount) else {
            return result
        }
        let plane = buffer.format.isInterleaved ? 0 : channel
        let stride = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let data = buffer.floatChannelData?[plane] else { return result }
            for i in 0..<frames {
                result[i] = data[i * stride + (buffer.format.isInterleaved ? channel : 0)]
            }
        case .pcmFormatInt16:
            guard let data = buffer.int16ChannelData?[plane] else { return result }
            for i in 0..<frames {
                result[i] = Float(data[i * stride + (buffer.format.isInterleaved ? channel : 0)]) / 32768.0
            }
        default:
            break
        }
        return result
    }

    /// 把 [Float] 寫回指定 channel（與 extractChannel 對應的格式）。
    private func writeChannel(_ buffer: AVAudioPCMBuffer, channel: Int, samples: [Float]) {
        let frames = min(samples.count, Int(buffer.frameCapacity))
        guard frames > 0, 0 <= channel, channel < Int(buffer.format.channelCount) else {
            return
        }
        let plane = buffer.format.isInterleaved ? 0 : channel
        let stride = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let data = buffer.floatChannelData?[plane] else { return }
            for i in 0..<frames {
                data[i * stride + (buffer.format.isInterleaved ? channel : 0)] = samples[i]
            }
        case .pcmFormatInt16:
            guard let data = buffer.int16ChannelData?[plane] else { return }
            for i in 0..<frames {
                data[i * stride + (buffer.format.isInterleaved ? channel : 0)] = Int16(clamping: Int((samples[i] * 32767.0).rounded()))
            }
        default:
            break
        }
    }
}
