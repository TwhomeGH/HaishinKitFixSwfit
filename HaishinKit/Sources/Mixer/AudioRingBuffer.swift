import Accelerate
import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

final class AudioRingBuffer: @unchecked Sendable {
    /// 一次 PTS 缺口的診斷；event 不包含 PCM，只保留時間與樣本數。
    struct GapEvent: Sendable {
        let sequence: UInt64
        let previousPTS: Double
        let currentPTS: Double
        let gapSamples: Int
        let mode: String
        let bufferedBefore: Int
        let bufferedAfter: Int
        let droppedSamples: Int
    }

    // 容量 24×1024 = 24576 samples ≈ 557ms @44.1k（原 16×1024≈371ms）。
    // 調大吸收更多 producer 節奏抖動，減少 PTS gap 造成的 skip 補 silence
    //（斷續的聽覺來源）。直播延遲本就 ~1s，多 186ms 可忽略。
    private static let bufferCounts: UInt32 = 24
    private static let numSamples: UInt32 = 1024
    private static let maxCapacity: Int = Int(AudioRingBuffer.numSamples * AudioRingBuffer.bufferCounts)

    var counts: Int {
        lock()
        defer { unlock() }
        return calculateCounts()
    }

    private func calculateCounts() -> Int {
        storedSamples + skip
    }

    private var head = 0
    private var tail = 0
    private var skip = 0
    private var storedSamples = 0
    // 累計診斷計數（AHealth 用）：由呼叫端取樣後自行算 delta。
    private var alignDropped = 0
    private var alignInserted = 0
    private var overflowDropped = 0
    private var skipInserted = 0
    private var alignFireCount = 0
    private var lastAlignDiff = 0
    private var sampleTime: AVAudioFramePosition = 0
    private var gapSequence: UInt64 = 0
    private var gapZeroFillCount = 0
    private var gapRebaseCount = 0
    private var gapJitterCount = 0
    private var gapFullResetCount = 0
    private var gapEventsStorage: [GapEvent] = []
    private var inputFormat: AVAudioFormat
    private var inputBuffer: AVAudioPCMBuffer
    private var outputBuffer: AVAudioPCMBuffer
    private var unfairLock = os_unfair_lock()

    init?(_ inputFormat: AVAudioFormat, bufferCounts: UInt32 = AudioRingBuffer.bufferCounts) {
        let capacity = min(Int(Self.numSamples * bufferCounts), AudioRingBuffer.maxCapacity)
        guard
            let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: Self.numSamples) else {
            return nil
        }
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(capacity)) else {
            return nil
        }
        self.inputFormat = inputFormat
        self.inputBuffer = inputBuffer
        self.outputBuffer = outputBuffer
    }

    private func lock() { os_unfair_lock_lock(&unfairLock) }
    private func unlock() { os_unfair_lock_unlock(&unfairLock) }

    // MARK: 診斷計數（累計）

    var alignDroppedSamples: Int { lock(); defer { unlock() }; return alignDropped }
    var alignInsertedSamples: Int { lock(); defer { unlock() }; return alignInserted }
    var overflowDroppedSamples: Int { lock(); defer { unlock() }; return overflowDropped }
    var skipInsertedSamples: Int { lock(); defer { unlock() }; return skipInserted }
    /// align 實際動手的次數（丟或補），用來判斷死區外是否仍在持續修正。
    var alignFireCountValue: Int { lock(); defer { unlock() }; return alignFireCount }
    /// 最近一次 align 看到的偏差（position - current，input 樣本單位；正=落後）。
    var lastAlignDiffValue: Int { lock(); defer { unlock() }; return lastAlignDiff }
    /// 最近缺口事件（最多 8 筆）；供 App 週期讀取後寫出 event-level 日誌。
    var gapEvents: [GapEvent] { lock(); defer { unlock() }; return gapEventsStorage }
    var gapZeroFillCountValue: Int { lock(); defer { unlock() }; return gapZeroFillCount }
    var gapRebaseCountValue: Int { lock(); defer { unlock() }; return gapRebaseCount }
    /// 來源 PTS 落在 resync 門檻內的倒退次數；保留時間軸、不重設。
    var gapJitterCountValue: Int { lock(); defer { unlock() }; return gapJitterCount }
    /// 來源 PTS 倒退超過 resync 門檻、實際清空緩衝並重建的次數。
    var gapFullResetCountValue: Int { lock(); defer { unlock() }; return gapFullResetCount }

    /// 小缺口補零、大缺口不補零而重建來源時間軸；保留既有緩衝內容。
    private func handleGapLocked(targetSampleTime: AVAudioFramePosition) {
        guard targetSampleTime > sampleTime else { return }
        let previous = sampleTime
        let gap = Int(targetSampleTime - previous)
        let bufferedBefore = calculateCounts()
        let droppedBefore = overflowDropped
        let maximumZeroFill = max(1, Int(AudioTimelinePolicy.samples(
            forSeconds: AudioTimelinePolicy.zeroFillMaxSeconds, rate: inputFormat.sampleRate)))

        let mode: String
        var discardedForGap = 0
        if gap > maximumZeroFill {
            // 大缺口不能把 gap 前的舊 buffer 黏到新時間軸前重播；直接丟棄
            // 過期的 pre-gap 片段並從新 PTS 重建，避免連續 rebase 後片段重複、
            // 順序錯亂與持續斷續。
            discardedForGap = max(0, storedSamples) + max(0, skip)
            head = 0
            tail = 0
            skip = 0
            storedSamples = 0
            sampleTime = targetSampleTime
            gapRebaseCount += 1
            mode = "rebase"
        } else {
            appendZeros(gap)
            skipInserted += gap
            gapZeroFillCount += 1
            mode = "zeroFill"
        }

        gapSequence &+= 1
        let event = GapEvent(
            sequence: gapSequence,
            previousPTS: Double(previous) / inputFormat.sampleRate,
            currentPTS: Double(targetSampleTime) / inputFormat.sampleRate,
            gapSamples: gap,
            mode: mode,
            bufferedBefore: bufferedBefore,
            bufferedAfter: calculateCounts(),
            droppedSamples: overflowDropped - droppedBefore + discardedForGap)
        gapEventsStorage.append(event)
        if gapEventsStorage.count > 8 {
            gapEventsStorage.removeFirst(gapEventsStorage.count - 8)
        }
    }

    func isDataAvailable(_ inNumberFrames: UInt32) -> Bool {
        return inNumberFrames <= counts
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else {
            return
        }
        let numSamples = Int(sampleBuffer.numSamples)
        guard numSamples <= AudioRingBuffer.maxCapacity else {
            skip += numSamples
            return
        }
        let targetSampleTime: CMTimeValue
        if sampleBuffer.presentationTimeStamp.timescale == Int32(inputBuffer.format.sampleRate) {
            targetSampleTime = sampleBuffer.presentationTimeStamp.value
        } else {
            targetSampleTime = Int64(Double(sampleBuffer.presentationTimeStamp.value) * inputBuffer.format.sampleRate / Double(sampleBuffer.presentationTimeStamp.timescale))
        }
        lock()
        handleBackwardJumpLocked(to: targetSampleTime)
        if sampleTime == 0 {
            sampleTime = targetSampleTime
        }
        if inputBuffer.frameCapacity < AVAudioFrameCount(numSamples) {
            if let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(numSamples)) {
                self.inputBuffer = buffer
            }
        }
        inputBuffer.frameLength = AVAudioFrameCount(numSamples)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(numSamples),
            into: inputBuffer.mutableAudioBufferList
        )
        if status == noErr && kLinearPCMFormatFlagIsBigEndian == ((sampleBuffer.formatDescription?.audioStreamBasicDescription?.mFormatFlags ?? 0) & kLinearPCMFormatFlagIsBigEndian) {
            if inputFormat.isInterleaved {
                switch inputFormat.commonFormat {
                case .pcmFormatInt16:
                    let length = sampleBuffer.dataBuffer?.dataLength ?? 0
                    var image = vImage_Buffer(data: inputBuffer.mutableAudioBufferList[0].mBuffers.mData, height: 1, width: vImagePixelCount(length / 2), rowBytes: length)
                    vImageByteSwap_Planar16U(&image, &image, vImage_Flags(kvImageNoFlags))
                default:
                    break
                }
            }
        }
        // 小 gap 補零；大 gap 重建來源時間軸，避免靜音 overflow 擠掉歷史音訊。
        handleGapLocked(targetSampleTime: targetSampleTime)
        appendInternal(inputBuffer)
        unlock()
    }

    func append(_ audioPCMBuffer: AVAudioPCMBuffer, when: AVAudioTime) {
        let numSamples = Int(audioPCMBuffer.frameLength)
        guard numSamples <= AudioRingBuffer.maxCapacity else { return }
        lock()
        handleBackwardJumpLocked(to: when.sampleTime)
        if sampleTime == 0 {
            sampleTime = when.sampleTime
        }
        if inputBuffer.frameCapacity < audioPCMBuffer.frameCapacity {
            if let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: audioPCMBuffer.frameCapacity) {
                self.inputBuffer = buffer
            }
        }
        inputBuffer.frameLength = audioPCMBuffer.frameLength
        _ = inputBuffer.copy(audioPCMBuffer)
        handleGapLocked(targetSampleTime: when.sampleTime)
        appendInternal(inputBuffer)
        unlock()
    }

    func render(_ inNumberFrames: UInt32, ioData: UnsafeMutablePointer<AudioBufferList>?, offset: Int = 0) -> OSStatus {
        lock()
        defer { unlock() }
        return renderInternal(inNumberFrames, ioData: ioData, offset: offset)
    }

    /// 跨軌時間對齊（ReplayKit .audioApp / .audioMic 分軌交付，共用同一來源時鐘）。
    /// render 前以 main track 的 sampleTime 為基準，把本緩衝區的消耗前端對齊到
    /// `position`。兩軌的 `when.sampleTime` 都是來源端 PTS 派生（anchor 設在來源
    /// PTS 上、frame 間距由來源 PTS 推進），本質上落在同一條軸上 —— 這裡把「先到
    /// 先混」忽略掉的這個關係重新建立，來源 PTS 不再被丟棄：
    /// - 前端早於 `position` → 過期樣本（capture 時間早於目前混音位置）直接丟棄，
    ///   避免舊音訊以錯誤的相對位置混入，正是回音/梳狀濾波的來源。
    /// - 前端晚於 `position` → 前方補 silence，靜音到對齊點再開始輸出。
    /// 呼叫端（AudioMixerByMultiTrack.render）在 serial queue 上，本方法持鎖與
    /// append/render 互斥。mixer 的 `buffers[track]` 是以 outputFormat 建立的，
    /// 故 `position` 與本緩衝區的 `sampleTime` 同為 output 取樣率單位。
    func align(to position: Int64) {
        lock()
        defer { unlock() }
        let available = calculateCounts()
        let current = sampleTime - Int64(available)
        // behind > 0：本軌緩衝區起點落後播放頭（要丟 stale）；
        // behind < 0：超前（要補靜音）。
        let behind = position - current
        lastAlignDiff = Int(behind)
        // Deadband 與丟棄上限的決策集中在 AudioRingBufferAlignment，
        // 讓非 Apple 平台能編譯真碼驗證；這裡只負責套用。
        switch AudioRingBufferAlignment.decide(
            behind: behind, available: available, pendingSilence: skip, deadband: Self.alignDeadband) {
        case .none:
            break
        case .insertSilence(let samples):
            skip += samples
            alignInserted += samples
            alignFireCount += 1
            if Self.alignLogThreshold <= Int64(samples), logger.isEnabledFor(level: .trace) {
                logger.trace("AudioRingBuffer.align: inserted \(samples) silence to align at \(position)")
            }
        case .drop(let total, let fromSkip, let fromStored):
            // 先消耗 pending silence（skip），再消耗資料；上限由決策鎖在
            // 目前可丟的 counts，避免 storedSamples 被扣成負值。
            // alignDropped 只累計真正丟棄的樣本，不含補零的 skip。
            skip -= fromSkip
            alignDropped += fromStored
            var remaining = fromStored
            while 0 < remaining {
                let numSamples = min(remaining, Int(outputBuffer.frameCapacity) - tail)
                tail = (tail + numSamples) % Int(outputBuffer.frameCapacity)
                storedSamples -= numSamples
                remaining -= numSamples
            }
            alignFireCount += 1
            if Self.alignLogThreshold <= behind, logger.isEnabledFor(level: .trace) {
                logger.trace("AudioRingBuffer.align: dropped \(total) stale samples (skip \(fromSkip)) to align at \(position)")
            }
        }
    }

    /// align 僅在調整量 ≥ 此值（約 93ms @44.1k）時記錄 trace，
    /// 避免熱路徑上的 per-frame 日誌寫入。
    private static let alignLogThreshold: Int64 = 4096

    /// align 死區（樣本數，input 率）：|discrepancy| 在此門檻內視為量測抖動，
    /// 不修正，避免每幀微丟/微補造成細碎斷音。約 256 samples ≈ 5.8ms @44.1k。
    private static let alignDeadband: Int64 = 256

    private func renderInternal(_ inNumberFrames: UInt32, ioData: UnsafeMutablePointer<AudioBufferList>?, offset: Int = 0) -> OSStatus {
        guard Int(inNumberFrames) <= calculateCounts() else { return -1 }
        if 0 < skip {
            let numSamples = min(Int(inNumberFrames), skip)
            guard let bufferList = UnsafeMutableAudioBufferListPointer(ioData) else {
                return -1
            }
            zeroBuffer(bufferList, numSamples: numSamples, offset: offset)
            skip -= numSamples
            if 0 < inNumberFrames - UInt32(numSamples) {
                return renderInternal(inNumberFrames - UInt32(numSamples), ioData: ioData, offset: offset + numSamples)
            }
            return noErr
        }
        guard 0 < storedSamples else { return -1 }
        let numSamples = min(Int(inNumberFrames), Int(outputBuffer.frameCapacity) - tail, storedSamples)
        guard numSamples > 0 else { return -1 }
        guard let bufferList = UnsafeMutableAudioBufferListPointer(ioData) else {
            return -1
        }
        let channelCount = Int(inputFormat.channelCount)
        let bytesPerSample = Self.bytesPerSample(inputFormat.commonFormat)
        guard 0 < bytesPerSample else { return -1 }
        if inputFormat.isInterleaved {
            guard let dst = bufferList[0].mData,
                  let src = channelPointer(outputBuffer, channel: 0) else { return -1 }
            memcpy(dst.advanced(by: offset * channelCount * bytesPerSample),
                   src.advanced(by: tail * channelCount * bytesPerSample),
                   numSamples * channelCount * bytesPerSample)
        } else {
            for i in 0..<channelCount {
                guard let dst = bufferList[i].mData,
                      let src = channelPointer(outputBuffer, channel: i) else { continue }
                memcpy(dst.advanced(by: offset * bytesPerSample),
                       src.advanced(by: tail * bytesPerSample),
                       numSamples * bytesPerSample)
            }
        }
        tail += numSamples
        if tail == Int(outputBuffer.frameCapacity) {
            tail = 0
        }
        storedSamples -= numSamples
        if 0 < inNumberFrames - UInt32(numSamples) {
            return renderInternal(inNumberFrames - UInt32(numSamples), ioData: ioData, offset: offset + numSamples)
        }
        return noErr
    }

    private func zeroBuffer(_ bufferList: UnsafeMutableAudioBufferListPointer, numSamples: Int, offset: Int) {
        if inputFormat.isInterleaved {
            let channelCount = Int(inputFormat.channelCount)
            switch inputFormat.commonFormat {
            case .pcmFormatInt16:
                bufferList[0].mData?.assumingMemoryBound(to: Int16.self).advanced(by: offset * channelCount).update(repeating: 0, count: numSamples)
            case .pcmFormatInt32:
                bufferList[0].mData?.assumingMemoryBound(to: Int32.self).advanced(by: offset * channelCount).update(repeating: 0, count: numSamples)
            case .pcmFormatFloat32:
                bufferList[0].mData?.assumingMemoryBound(to: Float32.self).advanced(by: offset * channelCount).update(repeating: 0, count: numSamples)
            default:
                break
            }
        } else {
            for i in 0..<Int(inputFormat.channelCount) {
                switch inputFormat.commonFormat {
                case .pcmFormatInt16:
                    bufferList[i].mData?.assumingMemoryBound(to: Int16.self).advanced(by: offset).update(repeating: 0, count: numSamples)
                case .pcmFormatInt32:
                    bufferList[i].mData?.assumingMemoryBound(to: Int32.self).advanced(by: offset).update(repeating: 0, count: numSamples)
                case .pcmFormatFloat32:
                    bufferList[i].mData?.assumingMemoryBound(to: Float32.self).advanced(by: offset).update(repeating: 0, count: numSamples)
                default:
                    break
                }
            }
        }
    }

    func reset() {
        lock()
        resetLocked()
        unlock()
    }

    /// 倒退跳躍的分流：超過 resync 門檻才清空並重建；其餘視為抖動，
    /// 保留消費軸與 anchor，避免小倒退造成「部分重設」而永久錯位。
    private func handleBackwardJumpLocked(to targetSampleTime: AVAudioFramePosition) {
        guard sampleTime != 0, targetSampleTime < sampleTime else { return }
        let resyncSamples = AudioTimelinePolicy.samples(
            forSeconds: AudioTimelinePolicy.resyncSeconds, rate: inputFormat.sampleRate)
        if resyncSamples > 0, targetSampleTime < sampleTime - resyncSamples {
            resetLocked()
            gapFullResetCount += 1
        } else if sampleTime - targetSampleTime > Self.alignDeadband {
            gapJitterCount += 1
        }
    }

    /// 已持鎖時使用；不要在 reset() 內重複上鎖。
    private func resetLocked() {
        head = 0
        tail = 0
        skip = 0
        storedSamples = 0
        sampleTime = 0
    }

    @inline(__always)
    private func appendInternal(_ audioPCMBuffer: AVAudioPCMBuffer, offset: Int = 0) {
        let frameLength = Int(audioPCMBuffer.frameLength)
        guard offset < frameLength else { return }
        let capacity = Int(outputBuffer.frameCapacity)
        let effectiveOffset = max(offset, frameLength - capacity)
        sampleTime += Int64(effectiveOffset - offset)
        let numSamples = min(frameLength - effectiveOffset, capacity - head)
        guard numSamples > 0 else { return }
        discardStoredSamples(max(0, storedSamples + numSamples - capacity))
        let channelCount = Int(inputFormat.channelCount)
        let bytesPerSample = Self.bytesPerSample(inputFormat.commonFormat)
        guard 0 < bytesPerSample else { return }
        if inputFormat.isInterleaved {
            guard let dst = channelPointer(outputBuffer, channel: 0),
                  let src = channelPointer(audioPCMBuffer, channel: 0) else { return }
            memcpy(dst.advanced(by: head * channelCount * bytesPerSample),
                   src.advanced(by: effectiveOffset * channelCount * bytesPerSample),
                   numSamples * channelCount * bytesPerSample)
        } else {
            for i in 0..<channelCount {
                guard let dst = channelPointer(outputBuffer, channel: i),
                      let src = channelPointer(audioPCMBuffer, channel: i) else { continue }
                memcpy(dst.advanced(by: head * bytesPerSample),
                       src.advanced(by: effectiveOffset * bytesPerSample),
                       numSamples * bytesPerSample)
            }
        }
        head += numSamples
        storedSamples += numSamples
        sampleTime += Int64(numSamples)
        if head == capacity {
            head = 0
            let remaining = frameLength - effectiveOffset - numSamples
            if remaining > 0 {
                appendInternal(audioPCMBuffer, offset: effectiveOffset + numSamples)
            }
        }
    }

    /// 把 `count` 個 0 樣本寫進環形緩衝區尾端（PTS gap 的正確位置）並推進
    /// sampleTime。超過容量時只保留最後 capacity 個 0，前段直接推進時間軸。
    private func appendZeros(_ count: Int) {
        guard count > 0 else { return }
        let capacity = Int(outputBuffer.frameCapacity)
        if count > capacity {
            sampleTime += Int64(count - capacity)
        }
        var remaining = min(count, capacity)
        while remaining > 0 {
            let numSamples = min(remaining, capacity - head)
            zeroRingSamples(at: head, count: numSamples)
            head = (head + numSamples) % capacity
            storedSamples += numSamples
            sampleTime += Int64(numSamples)
            remaining -= numSamples
            discardStoredSamples(max(0, storedSamples - capacity))
        }
    }

    /// 把環形緩衝區 [offset, offset+count) 範圍的樣本清零。
    private func zeroRingSamples(at offset: Int, count: Int) {
        let channelCount = Int(inputFormat.channelCount)
        let bytesPerSample = Self.bytesPerSample(inputFormat.commonFormat)
        guard 0 < bytesPerSample else { return }
        if inputFormat.isInterleaved {
            guard let dst = channelPointer(outputBuffer, channel: 0) else { return }
            memset(dst.advanced(by: offset * channelCount * bytesPerSample), 0,
                   count * channelCount * bytesPerSample)
        } else {
            for i in 0..<channelCount {
                guard let dst = channelPointer(outputBuffer, channel: i) else { continue }
                memset(dst.advanced(by: offset * bytesPerSample), 0, count * bytesPerSample)
            }
        }
    }

    /// 以 AudioBufferList 的原始指標取得 channel，避免 float32/int32 被當成
    /// Int16 指標做 element offset（會錯位並造成爆音／靜音）。
    private func channelPointer(_ buffer: AVAudioPCMBuffer, channel: Int) -> UnsafeMutableRawPointer? {
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        guard channel >= 0, channel < list.count else { return nil }
        return list[channel].mData
    }

    private static func bytesPerSample(_ format: AVAudioCommonFormat) -> Int {
        switch format {
        case .pcmFormatInt16: return 2
        case .pcmFormatInt32: return 4
        case .pcmFormatFloat32: return 4
        default: return 0
        }
    }

    private func discardStoredSamples(_ count: Int) {
        var remaining = min(count, storedSamples)
        let capacity = Int(outputBuffer.frameCapacity)
        while 0 < remaining {
            let numSamples = min(remaining, capacity - tail)
            tail = (tail + numSamples) % capacity
            storedSamples -= numSamples
            overflowDropped += numSamples
            remaining -= numSamples
        }
    }
}
