import Accelerate
import AVFoundation

// 單次 AVAudioConverter.convert 的輸出幀數。**必須與上游輸入幀數對齊**
// （ReplayKit 每幀 1024 samples）：AVAudioConverter 的輸入 callback 請求
// inNumberFrames == outputBuffer frameCapacity，若調大於輸入幀數，ring buffer
// 每次只有一幀（1024），converter 拿不到足夠輸入 → 回 .noDataNow → resample
// 停擺 → 整條音訊管線無輸出（audioInputFrames=0）。維持 1024。
// internal：OutputNode（AudioNode.swift）的 render buffer 需要同步引用。
let kAudioMixerTrack_frameCapacity: AVAudioFrameCount = 1024

protocol AudioMixerTrackDelegate: AnyObject {
    func track(_ track: AudioMixerTrack<Self>, didOutput audioPCMBuffer: AVAudioPCMBuffer, when: AVAudioTime)
    func track(_ track: AudioMixerTrack<Self>, errorOccurred error: AudioMixerError)
}

final class AudioMixerTrack<T: AudioMixerTrackDelegate> {
    let id: UInt8
    let outputFormat: AVAudioFormat
    weak var delegate: T?
    var settings: AudioMixerTrackSettings = .init() {
        didSet {
            settings.apply(audioConverter, oldValue: oldValue)
        }
    }
    var inputFormat: AVAudioFormat? {
        return audioConverter?.inputFormat
    }
    private var inSourceFormat: CMFormatDescription? {
        didSet {
            guard inSourceFormat != oldValue else {
                return
            }
            if logger.isEnabledFor(level: .info) {
                // 診斷：印出每軌來源格式（sampleRate/channels），確認 ReplayKit
                // mic/app 各是幾聲道，避免「輸出是 mono」到底是來源 mono 還是
                // 管線誤 downmix 的誤判。
                if let format = AVAudioUtil.makeAudioFormat(inSourceFormat) {
                    logger.info("audio track \(id) source format: \(format.sampleRate)Hz \(format.channelCount)ch interleaved=\(format.isInterleaved)")
                }
            }
            setUp(inSourceFormat)
        }
    }
    private var audioTime = AudioTime()
    private var timelineAudit = AudioTimelineAudit()
    // 來源 PTS 的最後值（秒）。只有真正的不連續才重建 anchor；正常連續幀
    // 不再每幀覆寫時間，避免兩軌混音時播放頭被反覆拉動。
    private var lastSourceTime: Double?
    private var ringBuffer: AudioRingBuffer?
    private var inputBuffer: AVAudioPCMBuffer?
    private var outputBuffer: AVAudioPCMBuffer?
    // 累計診斷計數（AHealth 用）；只在 mixer 專用 queue 上寫入。
    private(set) var outputFrames = 0
    private(set) var resampleNoDataCount = 0
    private var converterCalls = 0
    private var converterHaveDataCalls = 0
    private var converterInputRanDryCalls = 0
    private var converterEndOfStreamCalls = 0
    private var converterErrorCalls = 0
    private var converterInputFramesRequested = 0
    private var converterInputFramesSupplied = 0
    private var converterOutputFrames = 0
    private var converterZeroOutputCalls = 0
    private var converterInputBlockHaveDataCalls = 0
    private var converterInputBlockNoDataNowCalls = 0
    private var converterRebuilds = 0
    private var converterLastStatus = "idle"
    private var converterLastError: String?
    private var converterInputFormat = ""
    private var converterOutputFormat = ""
    private var outputChannelRMS: [Float] = []
    private var audioConverter: AVAudioConverter? {
        didSet {
            guard let audioConverter else {
                return
            }
            audioConverter.downmix = settings.downmix
            if let channelMap = settings.validatedChannelMap(audioConverter) {
                audioConverter.channelMap = channelMap.map { NSNumber(value: $0) }
            } else {
                let inputChannels = Int(audioConverter.inputFormat.channelCount)
                let outputChannels = Int(audioConverter.outputFormat.channelCount)
                switch (inputChannels, outputChannels) {
                case (1, 1):
                    audioConverter.channelMap = [0]
                case (1, 2):
                    audioConverter.channelMap = [0, 0]   // mono → stereo：複製到雙聲道
                case (2, 2):
                    audioConverter.channelMap = [0, 1]   // stereo → stereo：直通
                default:
                    // 下混（input > output）或 >2 聲道：**不設 channelMap**（channelMap
                    // 非 optional，保留其預設），讓 downmix 依 channel layout 做 L+R
                    // 平均，而不是只取左聲道丟掉右聲道。（channelMap 是「一對一」映射，
                    // 無法表達相加，下混只能靠 downmix。）
                    audioConverter.downmix = true
                }
            }
            audioConverter.primeMethod = .normal
        }
    }

    init(id: UInt8, outputFormat: AVAudioFormat) {
        self.id = id
        self.outputFormat = outputFormat
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        inSourceFormat = sampleBuffer.formatDescription
        noteSourceTime(sampleBuffer.presentationTimeStamp.seconds)
        if !audioTime.hasAnchor {
            audioTime.anchor(sampleBuffer.presentationTimeStamp, sampleRate: outputFormat.sampleRate)
        }
        timelineAudit.input(pts: sampleBuffer.presentationTimeStamp.seconds,
                            frames: CMSampleBufferGetNumSamples(sampleBuffer),
                            rate: inputFormat?.sampleRate ?? 0)
        ringBuffer?.append(sampleBuffer)
        resample()
    }

    func append(_ audioBuffer: AVAudioPCMBuffer, when: AVAudioTime) {
        inSourceFormat = audioBuffer.format.formatDescription
        if when.sampleRate > 0 {
            noteSourceTime(Double(when.sampleTime) / when.sampleRate)
        }
        if !audioTime.hasAnchor {
            audioTime.anchor(when)
        }
        timelineAudit.input(pts: when.isSampleTimeValid ? Double(when.sampleTime) / when.sampleRate : .nan,
                            frames: Int(audioBuffer.frameLength), rate: audioBuffer.format.sampleRate)
        ringBuffer?.append(audioBuffer, when: when)
        resample()
    }

    /// 來源時間跳躍時重建 anchor；來源端可以主動送新 PTS，但不能在每個
    /// 連續幀上覆寫，否則跨軌對齊會被反覆拉動。
    private func noteSourceTime(_ seconds: Double) {
        guard seconds.isFinite else { return }
        if let lastSourceTime {
            switch AudioTimelinePolicy.classify(seconds - lastSourceTime) {
            case .rebaseForward:
                timelineAudit.reset(reason: "sourceGap")
                audioTime.reset()
                audioConverter?.reset()
            case .resyncBackward:
                timelineAudit.reset(reason: "sourceRegression")
                audioTime.reset()
                audioConverter?.reset()
            case .continuous, .zeroFillForward, .jitterBackward:
                // 小缺口由 ring buffer 補零；小幅倒退視為抖動、保留既有時間軸，
                // 避免 anchor 被清掉但 ring buffer 未重設而永久錯位。
                break
            }
        }
        lastSourceTime = seconds
    }

    @inline(__always)
    private func resample() {
        guard let outputBuffer, let inputBuffer, let ringBuffer else {
            return
        }
        // resample 在 AudioMixerByMultiTrack 的專用 serial queue 上執行
        //（方案 C：convert 不再佔用 MediaMixer actor）。無界迴圈只霸佔自己
        // 的 queue，不影響 video/actor；正常情況每 append 轉一幀就 .noDataNow
        // 結束，積壓時一次消化全部才能追上延遲、避免 ring buffer 滿掉幀。
        // 實測 audioInputFrames=audioFrames=43-45/s（44.1k/1024 即時節奏），
        // 完全吃得動，不需要任何渲染上限。
        let framesBefore = outputFrames
        var status: AVAudioConverterOutputStatus? = .endOfStream
        repeat {
            converterCalls += 1
            var error: NSError?
            status = audioConverter?.convert(to: outputBuffer, error: &error) { inNumberFrames, status in
                converterInputFramesRequested += Int(inNumberFrames)
                // 只提供「完整幀數」：ring buffer 累積夠 inNumberFrames 才
                // render，不足回 .noDataNow（資料留待下次 append 累積）。
                // ⚠️ 不可改為 min(inNumberFrames, 可用) 的部分幀餵入 —
                // 會讓 outputBuffer.frameLength 非 1024 對齊，下游
                // AudioMixerByMultiTrack.mix() → AudioUnitRender 用非對齊
                // 幀數拉取 AudioRingBuffer，造成樣本錯位 → 電磁音/爆音。
                if inNumberFrames <= ringBuffer.counts {
                    converterInputFramesSupplied += Int(inNumberFrames)
                    converterInputBlockHaveDataCalls += 1
                    _ = ringBuffer.render(inNumberFrames, ioData: inputBuffer.mutableAudioBufferList)
                    inputBuffer.frameLength = inNumberFrames
                    status.pointee = .haveData
                    return inputBuffer
                } else {
                    converterInputBlockNoDataNowCalls += 1
                    status.pointee = .noDataNow
                    return nil
                }
            }
            converterLastStatus = Self.converterStatusName(status)
            switch status {
            case .haveData:
                converterHaveDataCalls += 1
                converterOutputFrames += Int(outputBuffer.frameLength)
                if outputBuffer.frameLength == 0 {
                    converterZeroOutputCalls += 1
                }
                timelineAudit.output(frames: Int(outputBuffer.frameLength), rate: outputFormat.sampleRate)
                outputFrames += 1
                outputChannelRMS = AudioMixerByMultiTrack.channelRMS(outputBuffer)
                delegate?.track(self, didOutput: outputBuffer.muted(settings.isMuted), when: audioTime.at)
                audioTime.advanced(AVAudioFramePosition(outputBuffer.frameLength))
            case .inputRanDry:
                converterInputRanDryCalls += 1
            case .endOfStream:
                converterEndOfStreamCalls += 1
            case .error:
                converterErrorCalls += 1
                converterLastError = error?.localizedDescription
                if let error {
                    delegate?.track(self, errorOccurred: .failedToConvert(error: error))
                }
            default:
                break
            }
        } while(status == .haveData)
        if let report = timelineAudit.report(now: ProcessInfo.processInfo.systemUptime) {
            logger.info("[AudioTimelineAudit] track=\(id) \(report) bufferedSamples=\(ringBuffer.counts) alignDropped=\(ringBuffer.alignDroppedSamples) alignInserted=\(ringBuffer.alignInsertedSamples) overflowDropped=\(ringBuffer.overflowDroppedSamples) skipInserted=\(ringBuffer.skipInsertedSamples)")
        }
        // 此 append 完全沒產出 = ring buffer 來不及提供完整輸入塊（underrun）。
        if outputFrames == framesBefore {
            resampleNoDataCount += 1
        }
    }

    /// 累計診斷快照；呼叫端必須在 mixer 專用 queue 上讀取（見 AudioMixerByMultiTrack）。
    var diagnosticsSnapshot: AudioPipelineDiagnostics.Track {
        AudioPipelineDiagnostics.Track(
            trackId: id,
            outputFrames: outputFrames,
            resampleNoDataCount: resampleNoDataCount,
            alignDroppedSamples: ringBuffer?.alignDroppedSamples ?? 0,
            alignInsertedSamples: ringBuffer?.alignInsertedSamples ?? 0,
            overflowDroppedSamples: ringBuffer?.overflowDroppedSamples ?? 0,
            skipInsertedSamples: ringBuffer?.skipInsertedSamples ?? 0,
            ringBufferCounts: ringBuffer?.counts ?? 0,
            alignFireCount: ringBuffer?.alignFireCountValue ?? 0,
            lastAlignDiff: ringBuffer?.lastAlignDiffValue ?? 0,
            converter: AudioPipelineDiagnostics.Converter(
                convertCalls: converterCalls,
                haveDataCalls: converterHaveDataCalls,
                noDataNowCalls: converterInputBlockNoDataNowCalls,
                inputRanDryCalls: converterInputRanDryCalls,
                endOfStreamCalls: converterEndOfStreamCalls,
                errorCalls: converterErrorCalls,
                inputFramesRequested: converterInputFramesRequested,
                inputFramesSupplied: converterInputFramesSupplied,
                outputFrames: converterOutputFrames,
                zeroOutputCalls: converterZeroOutputCalls,
                inputBlockHaveDataCalls: converterInputBlockHaveDataCalls,
                inputBlockNoDataNowCalls: converterInputBlockNoDataNowCalls,
                converterRebuilds: converterRebuilds,
                lastStatus: converterLastStatus,
                lastError: converterLastError,
                inputFormat: converterInputFormat,
                outputFormat: converterOutputFormat
            ),
            outputChannelRMS: outputChannelRMS,
            gapEvents: (ringBuffer?.gapEvents ?? []).map {
                AudioPipelineDiagnostics.GapEvent(
                    sequence: $0.sequence, previousPTS: $0.previousPTS,
                    currentPTS: $0.currentPTS, gapSamples: $0.gapSamples,
                    mode: $0.mode, bufferedBefore: $0.bufferedBefore,
                    bufferedAfter: $0.bufferedAfter, droppedSamples: $0.droppedSamples)
            },
            gapZeroFillCount: ringBuffer?.gapZeroFillCountValue ?? 0,
            gapRebaseCount: ringBuffer?.gapRebaseCountValue ?? 0,
            gapJitterCount: ringBuffer?.gapJitterCountValue ?? 0,
            gapFullResetCount: ringBuffer?.gapFullResetCountValue ?? 0
        )
    }

    private static func converterStatusName(_ status: AVAudioConverterOutputStatus?) -> String {
        switch status {
        case .some(.haveData): return "haveData"
        case .some(.inputRanDry): return "inputRanDry"
        case .some(.endOfStream): return "endOfStream"
        case .some(.error): return "error"
        case .none: return "idle"
        @unknown default: return "unknown"
        }
    }

    private func setUp(_ inSourceFormat: CMFormatDescription?) {
        guard let inputFormat = AVAudioUtil.makeAudioFormat(inSourceFormat) else {
            delegate?.track(self, errorOccurred: .failedToCreate(from: inputFormat, to: outputFormat))
            return
        }
        ringBuffer = .init(inputFormat)
        inputBuffer = .init(pcmFormat: inputFormat, frameCapacity: kAudioMixerTrack_frameCapacity * 4)
        outputBuffer = .init(pcmFormat: outputFormat, frameCapacity: kAudioMixerTrack_frameCapacity)
        if logger.isEnabledFor(level: .info) {
            logger.info("inputFormat:", inputFormat, ", outputFormat:", outputFormat)
        }
        timelineAudit.reset(reason: "formatChanged")
        audioTime.reset()
        lastSourceTime = nil
        converterRebuilds += 1
        converterInputFormat = String(describing: inputFormat)
        converterOutputFormat = String(describing: outputFormat)
        audioConverter = .init(from: inputFormat, to: outputFormat)
    }
}
