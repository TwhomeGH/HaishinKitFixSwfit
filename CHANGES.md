# HaishinKitFixSwfit — 改動說明

## 2026.12.29 iOS 測試分段與失聯診斷（GMT+8）

- 保留三個 macOS job，將 RTMP、HaishinKit、RTC 與 iOS TSan 分成 Simulator、Build、Test 及收尾。每段結束先保存診斷，使用同一台 Mac 與相同建置路徑。
- 增加 CoreSimulator 預檢及無輸出監測，僅在持續沉默且連續健康檢查失敗時提前中止。測試逾時不再盲目重試。時限與驗收方式見 [iOS Runner 說明](Docs/CI_IOS_TEST_RUNNER.md)。

## 2026.12.29 音訊序列標頭與首幀診斷（GMT+8）

- AAC／Opus 格式只在標頭成功入列後生效。失敗略過該筆壓縮音訊並於下一筆重試，不推進 RTMP 音訊時鐘。
- 在啟動編碼器前安裝日誌回呼，記錄首筆輸入、過濾、同步丟棄、編碼提交及影音封包入列。新增跨平台啟動驗證與 Apple AAC-LC 標頭測試。

## 2026.12.29 RTMP 首次發布失敗回復（GMT+8）

- 等待伺服器確認期間使用 `.publish`，收到 `NetStream.Publish.Start` 才切換為 `.publishing`、啟動影音 Codec 並保存續播目標。依賴 readyState 的呼叫端應等候確認後再送入媒體。
- 發布拒絕、逾時或取消後撤銷等待、輸出佇列和舊 stream ID。連線仍有效時嘗試送出 deleteStream，不另等 Unpublish.Success。斷線保留已成功的續播目標，使用者停止等待中的發布則清除。
- 取消建立串流時釋放本地資源，遲到的 stream ID 僅對原連線送出刪除命令。影音重建會先核對發布世代，再同步停止與重建兩個 Codec。傳輸重置時清除舊回覆與已提交的音訊標頭。
- RTMPStreamPublishTests 共九項。早期六例曾以抽取邏輯和替代網路、Codec 模擬。完整 Apple 測試與重建競態待驗。

## 2026.12.28 整併 Swift Tests 的 macOS 工作（GMT+8）

- 七次 Mac 分配減為三次。核心工作共用建置環境，RTC 獨立執行，TSan 透過共用 action 依序測 macOS 與 iOS。保留 Linux 驗證、iOS 即時日誌及分平台產物重試。RTC 需等待整個核心工作結束，遠端耗時與 Apple 測試仍待驗收。

## 2026.12.16 音訊大 gap rebase 丟棄舊片段；keyframe frame count 不再由 expectedFrameRate 換算（GMT+8）

- `AudioRingBuffer` 的大 PTS gap rebase 原本只把 `sampleTime` 移到新 PTS、保留 gap 前 buffered samples；連續 rebase 會把舊片段黏到新片段前重播，造成背景停頓後音訊持續斷續／破損。現在 rebase 會清掉舊 `storedSamples`／`skip`，從新 PTS 乾淨重建；`GapEvent.droppedSamples` 計入被丟棄的 pre-gap 樣本。
- `AudioMixerTrack.noteSourceTime` 在 forward rebase／backward resync 時同時重設 AVAudioConverter 狀態，避免轉換器殘留舊片段。
- `VideoCodecSettings.makeKeyFrameIntervalOptions` 不再用 `expectedFrameRate` 換算 `MaxKeyFrameInterval`；`expectedFrameRate` 只作 VT bitrate／hint，frame count 只依明確 `frameInterval` 或實測幀率，避免 VFR／熱降頻時固定 120 frames 被拉成 2.4 秒 GOP。
- `VideoCodec.refreshMeasuredRateOptions` 即使使用者指定了 `expectedFrameRate`，仍會隨實測幀率更新 keyframe frame count（但不覆寫使用者宣告的 VT expectedFrameRate hint）。
- 更新 `AudioRingBufferTests`（rebase 丟棄 stale、連續 rebase 只留最新片段）與 `VideoCodecSettingsTests`（expectedFrameRate 不產生 frame count）。本機 `swiftc -parse` 通過；Apple 測試待 CI。

## 2026.12.15 輸出時鐘加入 prebuffer lead（GMT+8）

- `AudioMixerByMultiTrack` 的獨立輸出時鐘啟動時比來源 PTS 落後 40 ms，作為輸入 1024-frame 區塊抖動的 lead buffer。
- 先前輸出時鐘沒有 lead：來源以 1024-frame 區塊交付，ring buffer 常在 0 附近，10 ms timer 偶爾在下一塊抵達前產生整段靜音（clock2 日誌 `mixed zero≈6%`）。
- 本機 `swiftc -parse` 通過；仍需新測試包驗證 `mixed zero` 是否降至接近 0。

## 2026.12.15 混音輸出 clone，避免後續 render 覆寫已交付 buffer（GMT+8）

- `AudioMixerByMultiTrack.mix` 交付 delegate 的是 `OutputNode` 內部 buffer 的 clone；先前後續靜音 render 會覆寫測試或消費者保留的 buffer。
- 修正獨立的 `test48000_2ch` 間歇失敗，沒有改測試期待值；`OutputNode` 重用 buffer 的生命週期契約改為消費者收到獨立快照。
- `4d3cc325` 的 HaishinKit CI 全綠（macOS／iOS／TSan／RTC／RTMP）。

## 2026.12.14 雙軌音訊改用獨立輸出時鐘（GMT+8）

- `AudioMixerByMultiTrack` 不再由任何一軌 callback 推進 `sampleTime`；任一有資料的 producer 只 append／resample／ring buffer，輸出由 host uptime 驅動的獨立 output clock 推進。
- 時鐘只在第一筆真實資料到達後啟動，避免啟動時先輸出 silence 把晚到的 App／mic 資料擠掉；背景恢復時單次最多補 250ms，避免巨大尖峰。
- 移除 `mainTrack`／`activeClockTrack`／`MixClockAdvance` 在執行時鐘上的作用；`mainTrack` 只保留設定相容與格式 fallback。
- 兩軌都是平等 producer：沒有資料、音量 0、暫時停止的軌只貢獻靜音，不影響另一軌，也不改變輸出時鐘。
- 資料不足一個 output block 時先鋪零，不讓 `AudioUnitRender` 回錯；render 失敗時停止本次追趕，不進入無進展迴圈。
- 本機 `swiftc -parse` 通過；Apple 端 mixer 行為與 A–F 六情境待 CI／實測。

## 2026.12.13 修正混音時鐘倒退造成的音訊撕裂（GMT+8）

- 新增 Foundation-only `AudioClockRebase`：播放頭只能初始化前進或往後方前進；新時鐘位置在目前播放頭後方時拒絕倒退，避免同一段音訊被 `advanceMix` 重混。
- `AudioMixerByMultiTrack.track(_:didOutput:when:)` 的時鐘換手與來源跳躍改用此決策；拒絕倒退時不重設 `sampleTime` 與 `anchor`，讓新軌舊樣本由 `align` 丟棄。
- `AudioWorkAudit` 新增 `clockRewindPrevented` 與 `clockRewind{...}` 摘要；`AudioPipelineDiagnostics` 公開 `clockRewindPrevented`。
- 新增 `AudioClockRebaseTests`、`.cortexkit/verify-audio-clock-rebase.swift` 與 runner 登錄；本機 harness 7 項檢查通過。
- 本機 `swiftc -parse` 與 `git diff --check` 通過；Apple 端混音行為與實機音訊仍需 CI／實測。

## 2026.12.11 直播影片長 gap 上限（GMT+8）

- 問題：ScreenCaptureKit 曾出現 video 回呼 starvation（約 2.05–2.59 秒），audio 持續；RTMP 時間軸保留整段 gap，播放器看到 video-only 空洞後可能停在後段不回來。
- `RTMPTimestamp.update` 新增可選 `maxForwardGapSeconds`；`RTMPStream` 對 video 明確傳入 2 秒上限。短於上限的 VFR gap 仍保留，超過時壓縮成上一個正常 delta，並記錄 `RTMPTimestamp gap compressed`。
- `publish timeline` 的 `videoCompensation` 改為顯示影片 clamp 次數，不再固定 0。
- 新增 `videoForwardGapCapOnlyCompressesLongGap` 測試：1.967 秒 gap 保留、3 秒 gap 壓縮；既有 extended timestamp 測試仍使用未設上限的呼叫，保留原行為。
- 本機 `swiftc -parse`／`swift test` 待 Apple 環境；尚未更新 ReplyKit pin。

## 2026.12.11 音訊輸出格式不依賴 app 軌第一筆 sample（GMT+8）

- `AudioMixerSettings` 新增由 `sampleRate`／`channels` 直接建立 output format 的路徑；`AudioMixerByMultiTrack` 在設定套用時先採用明確格式，不再要求 `outputFormatTrack`（app）先送 sample。
- `append` 在 output format 尚未建立時，會接受第一個有資料的軌作為 fallback；mic-only 或 app 完全沒有 sample 時仍可建立 mixer 並輸出。
- `outputFormatTrack` 降級為 `sampleRate`／`channels` 為 0 時的格式提示；`mainTrack` 仍只負責混音時鐘。
- 新增 `AudioMixerByMultiTrackTests.micOnlyWithoutAppTrack`：只有 mic 軌、app 沒有 sample、明確 48k/2ch 時必須輸出 2ch。
- 本機 `swiftc -parse` 通過；Apple SDK 編譯與測試待 CI。

## 2026.12.07 04:35 修正音訊診斷計時器協定型別（GMT+8）

- workAuditTimer 改為 `(any DispatchSourceTimer)?`，符合 ExistentialAny 設定，處理 CI 的協定型別警告；不改計時器生命週期或診斷行為。
- 本機 Swift 語法與差異檢查通過；Apple SDK 編譯結果待 CI。

## 2026.12.07 04:31 sync2 音訊工作診斷（GMT+8）

- 新增 AudioWorkAudit：在音訊 queue 之外每秒取樣，正常 30 秒摘要，首次等待／執行超過 1 秒或渲染無進展於下一 tick 回報；系統暫停時 timer 亦不保證執行，wall-clock 間隔不是阻塞定論。
- 記錄待處理工作數、來源音訊時長、峰值、等待／處理耗時、渲染失敗與無進展、補幀峰值、時鐘切換前後軌道及播放頭差、略過區塊與設定要求／套用世代。設定套用表示 applySettings 返回，不保證底層 AudioUnit 每項設定成功。
- 時間追蹤最多 512 筆且不持有 buffer；超出顯示 trackingMisses，trackedOldestWait 只是已追蹤等待下界，unknownDuration 明示無法計算的音訊時長。每個 mixer 有獨立識別碼，計數為該物件生命週期累計。
- 不修改 AEC、對齊、丟幀或原有 render 重試策略；已知無進展迴圈風險本批僅觀測。
- 新增 Swift Testing 回歸案例；純 Foundation Swift 6 型別檢查與可執行回歸通過（卡住觀測、限頻、追蹤上限、設定世代、渲染錯誤）。Apple SDK 整合與實機待 CI；尚未產出 sync2 IPA。

## 2026.11.29 CI：SwiftPM 認證與 xcodebuild SourcePackages 快取（GMT+8）

- 根因：iOS jobs 使用 `xcodebuild -derivedDataPath .build/ios-derived-<UUID>`，SwiftPM 會把 swift-docc-plugin／swift-docc-symbolkit clone 到該 DerivedData 的 `SourcePackages`；原本只快取 `.build/artifacts`、`.build/repositories` 與全域 cache，沒有包含這個路徑。
- 同時只有 `rtc-tests` 設定了 GitHub token／netrc；`rtmp-tests`、`haishinKit-tests`、macOS 與 TSan 在 cache miss 時只能匿名 clone，於是出現 `could not read Username for 'https://github.com'`，後面的 `libsrt binaryTarget could not be mapped` 只是套件解析失敗的連鎖訊息。
- 修正：新增 composite action `.github/actions/swiftpm-auth`，所有 Apple jobs 共用；xcodebuild 加 `-clonedSourcePackagesDirPath .build/SourcePackages`，快取該目錄並把 key 升為 `swiftpm-v3-*`。
- 驗證待本次 push 後的 Swift Tests；這不是套件版本或 binaryTarget 本身損壞。

## 2026.11.29 修正關鍵影格重複請求（GMT+8）

**問題**：`VideoEncoderOutputState.shouldForceKeyFrame` 在等待 keyframe 確認前，對每一顆輸入 frame 都回傳 true；`VideoCodec` 因此對 VT 佇列中的連續 frame 都送 `ForceKeyFrame`。當 callback 落後 2–3 幀時，每個 GOP 邊界會產生 2–3 個連續 IDR（實測 16–17ms 間隔），第一個邊界只有一個是 callback 尚未堆積。20 秒內 31 個關鍵影格正好是 `1 個初始 + 10 個邊界 × 3`，不是 VT 內建 interval 的單一 IDR。

**修正**：新增 `pendingKeyFrameRequestSeconds`；同一 keyframe 請求未確認前只送一次，成功 callback 或失敗／丟幀／yield 失敗才清除。若 0.5 秒內仍沒有回呼，才允許重試一次，避免硬體忽略請求時卡住。測試 `oneRequestPerGopBoundary` 覆蓋連續 frame 不重送。

**後續（2026.11.29）**：實測仍為每邊界 2 顆 IDR，代表上述修正只解決「同一手動請求重送」；剩下的是 VT 內建 `MaxKeyFrameIntervalDuration`／`MaxKeyFrameInterval` 與手動週期請求重疊。週期性手動請求改為 `interval + 0.5s` 的 fallback，讓 VT 先交回 keyframe；啟動／GOP 斷點後仍立即請求。

**注意**：這只修手動 `ForceKeyFrame` 的重複；若是 VT 內建 interval 與手動請求重疊，則由上面的 fallback 寬限處理。

## 2026.11.24 10:30 CI：SwiftPM 依賴單次下載與全域快取

- `macos-build` 成為唯一下載點：先解析依賴，再把 `.build/artifacts`、`.build/repositories` 與 SwiftPM 全域快取 `~/Library/Caches/org.swift.swiftpm` 存入 Actions cache。
- `rtc-tests`、`rtmp-tests`、HaishinKit macOS／iOS 與 TSan 都 `needs: macos-build` 並還原同一份 `swiftpm-v2-*` 快取；RTC 在 RTMP 編譯後才啟動，不再同時重抓約 101 MB。
- 根因：只快取 `.build/artifacts` 時，SwiftPM 仍會檢查全域 binary artifact 下載快取；94 MB 快取命中後日誌仍出現 `Downloading binary artifact`（沒有 `from cache`），代表缺的是 `~/Library/Caches/org.swift.swiftpm`。
- 驗證：Swift Tests run `45310825713` 八個 job 全綠，含 `RTCHaishinKit build + tests`；空 SDP 重試與 `RTCPeerConnectionLifecycleTests` 序列化已生效。

## 2026.11.24 10:06 VideoFrameTrace Codable 改用 any Decoder／any Encoder

- 修正 Swift 6 警告：`VideoFrameTrace` 的 `init(from:)`／`encode(to:)` 把協定當型別使用；改寫為 `any Decoder`／`any Encoder`，未來語言模式不會升級成錯誤。
- 編碼內容與舊 JSON 解碼行為不變；`sourcePTS`、`captureHostTime`、`captureTimeSource` 等欄位語意不變。
- 驗證：`swiftc -parse` 通過；實際 Codable 來回待 Apple CI 的既有 `VideoFrameTraceTests`。

## 2026.11.24 08:04 RTC offer 空 SDP 與生命週期測試序列化

- RTC CI 的 `createsOfferWithDataChannelThenCloses` 收到空 offer（`v=0`／`m=` 不存在），不是 A1 造成；libdatachannel 在 data channel 剛註冊時可能先回傳空 SDP。
- `CUtil.getString` 對 `size <= 0` 直接回空字串，避免建立零長度 C 緩衝區；`RTCPeerConnection.createSDP` 對空值／`notAvail` 做 10 次、每次 10ms 的有限重試，仍失敗才丟 `notAvail`，不再回傳空 SDP。
- `RTCPeerConnectionLifecycleTests` 改為 `.serialized`，避免 32 次建立／釋放的壓力測試與 offer 建立並行競爭。
- 驗證：語法檢查通過；`rtc-tests` 於 run `45310825713` 成功，空 SDP 重試與測試序列化已生效。

## 2026.11.24 07:35 A1：區分媒體 PTS 與真正抓幀時間

- `VideoFrameTrace` 新增 `captureHostTime` 與 `captureTimeSource`（Foundation-only `VideoFrameCaptureTimeSource`）；`sourcePTS` 仍是媒體 PTS，用於 A/V 配對。
- `AVContentSyncAudit` 的 `videoAge`／`ageSkew` 優先用真正的抓幀時間；`contentOffset` 仍用媒體 PTS，兩者不再混淆。摘要新增 `captureTime=hostTime|sourcePTS|missing`、`captureHostTimeSamples`、`captureTimeSources{...}`。
- `MediaMixer` 入口把 trace 的抓幀時間傳入 audit；輸出階段改讀 trace 的 `captureHostTime`，附件缺失時退回 `captureTime=missing`。
- 新增 `VideoFrameCaptureTimeSource.swift`，讓內容同步純邏輯可在非 Apple 平台驗證；`verify-av-content-sync` 加入 host-time 案例。
- 驗證：Windows harness 全數通過、`swiftc -parse` 通過；Apple 編譯與 SCK `displayTime` 實機由後續 run 驗證。這是 A1；A2 的依內容年齡丟棄與 A3 的 flush 事件尚未實作。

## 2026.11.24 06:42 新增編碼壓力快照（encoderPressure）

- 新增 Foundation-only `VideoEncoderPressureSnapshot`：把 `submitted`／`callbacks`／`delivered`、VT `pendingFrames`、編碼前佇列深度與等待、最近回呼耗時，合成 `normal`／`queueBacklog`／`vtBacklog`／`callbackSlow`／`throttling`／`dropping`／`unavailable`。
- `VideoPipelineSnapshot` 升為 `schemaVersion=4`，新增 optional `encoderPressure`；`summary` 同步輸出 `encoderPressure{...}`，舊 JSON 仍可解碼。
- 高水位預設 `max(2, ceil(expectedFrameRate / 12))`，使用者設定 `maxFrameDelayCount` 時優先；回呼耗時上限為 `max(50ms, 3 × 單幀時間)`。
- `outstandingSubmissions`／`undeliveredCallbacks` 是事件累計差值，跨 session 重建可能被放大，不能當即時 VT 佇列深度；目前積壓以 `pendingFrames`、`queued`、`oldestAgeSeconds` 為準。
- 新增 `HaishinKitTests/Util/VideoEncoderPressureSnapshotTests.swift`、`.cortexkit/verify-encoder-pressure.swift`；harness 增為 11 個。
- 驗證：Windows harness 23 項全通過、6 個改動檔 `swiftc -parse` 通過；Apple CI 與實機 VT 壓力情境待驗收。

## 2026.11.24 02:34 ContentSyncAudit 新增 mixer 輸出階段

- `MediaMixer` 在 `videoIO.output`／`audioIO.output` 以 `stage=mixerOutput` 配對混音後影音，量真正送進 encoder 的 A/V；入口維持 `stage=mixerInput`。
- 新增 `outputContentSyncDiagnostics()`；輸入／輸出分開累計、停止時各自補摘要。
- 輸出階段只有 `VideoFrameTrace` 附件沿 mixer 傳遞時才有來源抓幀時間；遺失時 `captureTime=missing`。
- 文件更新兩階段語意；純 audit 邏輯不變，Apple 端輸出接線由 CI 驗證。

## 2026.11.23 04:50 修正 AudioRingBufferAlignmentTests 的死區案例

- 「無可用樣本仍回報丟棄決策」原本用 `behind=100`（小於 deadband 256），`decide` 正確回 `.none`；改為 `behind=300` 才落在丟棄分支。
- macOS／iOS CI 只此一項失敗；RTC 的 `Sendable` 修正與其餘 195 項測試均通過。

## 2026.11.23 04:20 RTCLogger.Level 改為 Sendable（修正 macOS CI data race）

- `RTCLogger.Level` 是 public enum，跨模組送到 `RTCLogger` actor 時 Swift 6 會報 `sending 'level' risks causing data races`；加上 `Sendable`。
- 新增編譯期回歸測試 `loggerLevelIsSendable`，避免之後移除 conformance。
- 本機 Swift 6.3 未重現該診斷（工具鏈差異），以 macOS CI 為驗收。

## 2026.11.23 04:06 音視訊配對與內容年齡診斷（P2-2）

- 新增 Foundation-only `AVContentSyncAudit`：以 arrival 50ms 窗口配對主視訊／主音訊軌，記錄 `handedOffset`、`contentOffset`、`videoAge`／`audioAge`、`ageSkew` 與斜率。
- `contentOffset` 優先用 `VideoFrameTrace.sourcePTS`（加工前抓幀時間）；沒有時退化成 `handedOffset` 並標示 `captureTime=missing`，避免把「沒有抓幀時間」誤判為同步正常。
- `MediaMixer` 入口接入並輸出 `[ContentSyncAudit]`（30 秒節流、`contentLag` 首次超 1 秒立即回報、停止時補摘要）；新增 `contentSyncDiagnostics()`。
- 新增 `HaishinKitTests/Mixer/AVContentSyncAuditTests.swift`、`.cortexkit/verify-av-content-sync.swift`；CI harness 增為 10 個。
- 文件：`VideoPipelineDiagnostics.md` 新增配對／年齡語意與 trace 契約。
- 驗證：Windows harness 17 項全通過、runner 測試通過；Swift Testing 與 `MediaMixer` 實機接線待 Apple CI／實機。

## 2026.11.23 03:35 抽出 AudioRingBufferAlignment 純決策（align 真碼驗證）

- `AudioRingBuffer.align(to:)` 的死區、丟棄上限、pending silence 先消耗決策抽成 Foundation-only `AudioRingBufferAlignment.decide`；`align` 只負責套用與計數。
- `alignDropped` 維持只累計真正丟棄的資料樣本（不含 skip 補零）；trace 日誌改印實際丟棄量與 skip 拆分。
- `.cortexkit/verify-align.swift` 改為編譯真實的 `AudioRingBufferAlignment.swift`，保留 7 個端到端 buffer 情境；新增 `AudioRingBufferAlignmentTests`（Swift Testing）。
- `run_verify_harnesses.py` 的 align harness 來源同步更新；runner 改用 `-O` 編譯、UTF-8 stdio、執行逾時 300 秒，避免 AEC 在 Windows 除錯版過慢。
- 驗證：本機 9 個 harness 全通過（66 秒）；Apple CI 的實際 `align` mutation 待驗收。

## 2026.11.23 02:41 非 Apple 驗證 harness 納入 CI（A）

- 新增 `.github/scripts/run_verify_harnesses.py`：統一編譯並執行 `.cortexkit/verify-*.swift`；缺檔、未列清單、編譯或執行失敗皆回非零，並提供 `--list`／`--only`／`--verbose`。
- CI 新增 `verify-foundation`（Ubuntu + `swift:6.0`）：在真正非 Apple 環境執行 9 個 Foundation-only harness。
- 修正 `verify-keepalive` 的過期斷言：pong 對端需連續 3 次未回應才 `declareDead`，與 2026-10-20 的 `maxUnansweredProbes` 契約一致；這是 harness 漂移，原始碼正確。
- 新增 `.cortexkit/README.md` 說明孿生規則與執行入口；`.gitignore` 保留 README。
- 新增 runner 的 unittest（來源存在、無孤兒腳本、名稱唯一）；本機 Windows Swift 6.3 執行 9 個 harness 全通過。

## 2026.11.23 02:30 逐幀過濾原因診斷（P2）

- `VideoCodec.useFrame` 改為回傳 `VideoFrameFilterReason?`（beforeStart／nonMonotonic／adaptiveThrottle／frameInterval）；被過濾時記錄原因、PTS、最後接受 PTS、delta 與 uptime。
- 新增 `VideoFrameFilterState`（Foundation-only）：固定理由計數、連續／最長連續過濾影格數；接受影格只歸零連續數。
- `VideoPipelineEventsSnapshot` 新增 `filteredFrames`（optional，舊 JSON 相容）；`VideoPipelineSnapshot` 同步暴露並在摘要加 `filteredDetail{...}`。
- 新增 `VideoFrameFilterStateTests` 與 `.cortexkit/verify-video-frame-filter.swift`（Windows 13 項全通過）；Apple CI 與實機日誌待驗收。

## 2026.11.22 23:34 入口幀間隔與到達漂移診斷（P1）

- `SourceTimeAudit` 在有效性之外新增有效 PTS 之間的間隔：lastDelta、minDelta／maxDelta、negativeDeltas、duplicateDeltas、gapsOverHalfSecond（0.5–2s）、gapsOverTwoSeconds（≥2s）。
- 新增來源前進量與入口到達時間差的 lastDrift／maxAbsDrift；漂移門檻 1 秒，僅作觀測，不當成 A/V 偏移。
- 首次間隔／漂移異常即回報（event=negativeDelta／duplicateDelta／gapOver500ms／gapOver2s／arrivalDrift），其後異常限頻 30 秒；正常入口摘要保留。
- 負向與重複 PTS 分開計數且不納入 min／max；無效 PTS 不中斷前一筆有效值，跨無效區段的 delta 會完整反映。
- 新增 SourceTimeAuditTests 4 案例與 `.cortexkit/verify-source-time-interval.swift`（Windows 17 項全通過）；Apple CI 與實機日誌匯出待驗收。

## 2026.11.22 23:17 音訊時間軸不連續門檻統一（P0）

- `AudioRingBuffer` 的 `timestampResetThreshold` 由寫死 48,000 samples 改為「秒 × 實際取樣率」；44.1k／16k／96k 不再分別得到 1.09s／3s／0.5s。
- 新增 `AudioTimelinePolicy`（`zeroFillMaxSeconds=0.25`、`resyncSeconds=1.0`），anchor、兩個 ring buffer 與 mix clock 共用分類：前向 >0.25s 重建、倒退 ≤1s 視為抖動保留時間軸、>1s 才全面重設。
- 修正 0.25–1 秒來源倒退的「部分重設」：先前 anchor 被清但 ring buffer 未重設，`advanceMix` 會靜默略過該段；現在保留時間軸並計數。
- 診斷新增 `gapJitterCount`／`gapFullResetCount`（Track）與 `advanceSkippedBlocks`／`advanceSkippedFrames`／`clockSwitchCount`。
- 新增 `AudioTimelinePolicyTests` 與 `.cortexkit/verify-audio-timeline-policy.swift`（Foundation-only，Windows 16 項全通過）；Apple mixer 行為與實機 A/V 同步待 CI／實機驗收。

## 2026.11.22 22:58 二進位依賴盤點與 RTC 測試基線

- 新增 `Dependencies/`（libdatachannel、libsrt、openssl 的 manifest）與 `Docs/BINARY_DEPENDENCY_AUDIT.md`：記錄版本、來源、checksum、授權與缺口；本次只盤點，未升級或替換二進位。
- 第二輪核對：v0.24.6 起兩包改為 SwiftPM package、OpenSSL 改共享 `OpenSSL-Package`（不再內嵌），必須成對升級；arm64 自 v0.24.0 即為唯一架構，實際平台調升只有 visionOS 1.3。
- CI 新增 `RTCHaishinKit build + tests`（macOS 建置＋iOS 模擬器），為 RTC 首次納入 CI。
- 新增 `RTCPeerConnectionLifecycleTests`：offer／close、configuration 欄位映射、反覆建立與釋放、logger 全等級。
- 修正 `RTCPeerConnection` 預設初始化：`some` → `any`，`RTCPeerConnection()` 才能使用；原本 `RTCConfiguration.empty` 分支是死碼。
- 驗證：Swift 6.3 最小範例（`any`＋預設 `nil`、Optional 具體→存在型別）、`swiftc -parse`、CI YAML 解析均通過；Apple 編譯與 RTC 測試待 CI 首次執行。

## 2026.11.22 無效來源 PTS 入口診斷

- MediaMixer 的 CMSampleBuffer 入口新增 SourceTimeAudit，分影音軌記錄有效性、連續異常、恢復及首末異常原始 CMTime；到達單調時間獨立保留，不當成來源 PTS。
- 首次觀測／首次異常即回報，後續每 30 秒限頻，停止補摘要，啟動另開 session；不保留媒體、不新增 timer。明示 forwardedUnchanged／timestampFallback=none，不改原媒體處置。
- 新增限頻、異常計數、恢復與零 PTS 測試；Windows 純數值執行與語法檢查通過，Apple CI 及主 App 日誌匯出驗收待執行。


## 2026.11.22 修正同幀追蹤測試的無效 PTS 資料

- 測試影格工廠新增可指定 PTS 的參數，預設仍保持 invalid；正常交付測試明確使用 12 秒，分別驗證來源 10 秒、交付 11 秒與接收 12 秒，避免以 nil 與 NaN 比較。
- 新增無效來源／接收 PTS 保持未知及 JSON 可編碼案例；正式診斷邏輯不變。Windows 語法與差異檢查通過，Apple 測試待 CI 重跑。


## 2026.11.22 CI 編譯關卡與錯誤來源摘要

- macOS 快速編譯作為一般測試前置關卡；iOS suites 保留串行，TSan 改為所有一般測試成功後啟動，失敗摘要與產物收集仍會執行。
- 編譯錯誤清單去除 ANSI、去重來源診斷並以位置／原因呈現；排除 driver 附帶的巨量命令，缺來源診斷時明確標示未知，完整原始 log 仍保存。
- 新增摘要解析回歸案例；GitHub runner 實際排程與跳過行為待 CI 驗收。


## 2026.11.22 修正同幀追蹤的 CoreMedia 編譯錯誤

- VideoFrameTrace 改用 kCMAttachmentMode_ShouldPropagate；CMAttachmentMode 是 UInt32 別名，不能使用 CoreVideo 的 .shouldPropagate 寫法。
- Windows 語法與差異檢查通過；Apple SDK 型別檢查仍待 CI 重跑。

## 2026.11.22 同幀交付與音軌樣本時間稽核

- 新增 VideoFrameTrace 與保留舊簽名的 mixer 交付入口，按工作階段／影格序號保留來源、交付、底層接收與同次 VT 輸入／輸出 PTS；未提供追蹤時清除舊附件，未知不猜測。
- VideoFrameAudit 每 30 秒記錄最新、區間最慢編碼樣本與最多 8 筆週期歷史，分開交付等待、底層等待及編碼耗時，不持有影格。
- AudioTimelineAudit 記錄來源跨度與輸入／輸出 PCM 時長、補零／丟棄與緩衝計數；來源跳時或格式改變另開世代，保留有界重設前摘要。沒有修改時間補償演算法。
- 增加同幀配對、舊 session、未知附件、來源缺口、重設及不同取樣率測試。Windows 純數值 10 萬區塊驗證通過；Apple SDK 與 Swift Testing 執行待 CI。
- 主 App 套件更新與來源序號接入、離屏合成來源追蹤、逐幀丟棄原因及實機長時間驗收尚未完成。

## 2026.11.22 15:32 音訊累積速差與來源偏移診斷

- 修正來源 PTS 為零時第二筆再次被當成首筆的問題；改用已接收來源狀態判定初始化。
- preferredDelta 改以同音軌來源經過時間與 wire 累計時間（含毫秒餘數）比較，避免每包低於 80 ms 門檻的小速差無限累積。維持 80 ms 容忍範圍及每包最多 5 ms 修正，不參考另一軌完成順序。
- 來源時鐘大幅倒退時重建累積比較位移，避免後續正常音訊持續償還舊時鐘差；拒絕非有限、非正值或超出範圍的標稱封包時長。
- publish timeline 新增 relativeOffsetError：wire 的 video-minus-audio 減去來源的 video-minus-audio。標記 clockComparison=unverified、contentSync=notMeasured，不當作實際內容同步或自動校正量。
- 新增零起點／重設、兩軌交付順序、長時間正負速差、倒退後恢復及無效封包時長測試。Windows Swift 語法檢查通過，Apple SDK 編譯與測試執行待 CI。
- 尚未切換共同起播原點；各軌首筆各自歸零仍是已知限制，需另做有界起播協調。此修正未證明能解決實測的數秒畫面落後。

## 2026.11.11 22:10 編碼輸入緩衝 API 與音訊缺口策略

- `StreamConvertible` 新增 `setVideoInputBufferLimits(bytes:duration:)`，可在不直接操作 actor 屬性的情況下更新 `maxVideoBufferBytes`／`maxVideoBufferDuration`；呼叫會即時更新既有 queue。
- `AudioRingBuffer` 的來源 PTS 缺口改為大小分流：250 ms 內補零，超過則重建來源時間軸（`rebase`）。大型缺口不再用數秒靜音塞滿環形緩衝，避免把仍在 queue 的歷史音訊擠掉。
- 新增 `AudioPipelineDiagnostics.GapEvent` 與每軌最近 8 筆缺口：sequence、前後 PTS、gapSamples、mode、緩衝前後量與 droppedSamples；`AudioPipelineDiagnostics.Track` 增加 `zeroFill`／`rebase` 累計數。
- `AudioMixerTrack` 在來源時間跳躍超過 0.25 秒時重建 `AudioTime` anchor，與 ring buffer 的 rebase 策略一致。
- 新增 `AudioRingBufferTests`：大缺口保留既有音訊並 rebase、小缺口補零並記錄事件；`StreamConvertible` 測試 stub 補上新 API。
- ReplyKit 需把 `Package.resolved` 指向本提交；App 端以 `[CaptureAudioGap]` 記錄事件。

## 2026.11.09 23:40 音訊時間軸、環形緩衝與 VT 健康

- 音訊主時鐘：`AudioMixerByMultiTrack` 新增 `activeClockTrack`，只在 main 停止、接手軌停止或 main 恢復時切換；正常連續幀不再每幀覆寫 `sampleTime`。`MixClockAdvance` 新增 `mainIsActive`，main 停止後由其他軌接手。
- 音訊環形緩衝：copy／render／zero 改走 `AudioBufferList.mData` 原始指標，修正 Float32／Int32 被當成 Int16 指標的 byte offset；來源 PTS 倒退超過約 1 秒時重建緩衝。`AudioMixerTrack` 的 `AudioTime` 只在不連續時重建 anchor。
- 新增 Mixer track 的 AVAudioConverter 診斷：convert 狀態、input callback 請求／供應 frames、輸出 frames、zero output、重建、格式與錯誤。
- Keyframe：`maxKeyFrameIntervalDuration == 0` 改為真正的 automatic，不送 duration／frame interval option；PTS 大幅倒退時重置 keyframe 等待。
- VT 健康：`VideoEncoderHealth` 區分 vtDrop／outputRejected／waitingKeyFrame／throughputThrottle／ptsReset／failure，加入 pendingFrameCount；`VideoPipelineSnapshot` schema 3 新增 `encoderHealth`。
- 動態範圍：補中文註釋；`VideoCaptureUnit` 不再用 `try?` 吞掉相機動態範圍錯誤，`MediaMixer.setDynamicRangeMode` 會把錯誤往上回傳。
- FPS：`MediaMixer.setFrameRate` 明確只控制相機 frame rate，新增 `setDisplayFrameRate` 控制 offscreen display link；`frameRate` 與 display FPS 脫鉤。
- 尚未 push；Apple CI／實機驗收待執行。AVAudioConverter 目前只接到 Mixer track，AAC `AudioCodec` 的 encoder converter 尚未接入同一摘要。

## 2026.10.25 00:48 補強同幀編碼與 RTMP 入列時間診斷

- VT 成功回呼保留同幀提交 PTS、輸出 PTS／DTS、單調耗時與 session 識別；舊 session 回呼不污染新觀測。
- RTMP 編碼快照新增各軌首筆嘗試、首筆成功入列與最新入列結果，並加入低頻 publish media timing 日誌。
- 音訊吞吐計數改為入列成功才增加；更正整個壓縮 buffer duration 的註釋。
- 新增診斷契約測試；Apple CI／實機驗收待執行，未變更影音時間戳演算法。
- 使用與限制見 Docs/AV_TIMESTAMP_ALIGNMENT.md。

## 2026.10.24 05:46 補強模擬器開機故障診斷與重試

- iOS 共用執行器固定指定 runtime，workflow env 固定為 27.0，不依賴尚未建立的 repository variable，也不自動選最新版本。
- 保留開機失敗原始退出碼、各階段耗時與日誌尾段；服務無回應時停止清理及重試並保留 UDID。
- 僅服務查詢與清理成功時，開機失敗可換新裝置重試一次；不跳過測試或重啟共用服務。
- Python 回歸測試涵蓋服務失聯、可恢復開機失敗與 runtime 不自動升級；實際 runner 驗收待 CI。

## 2026.10.24 05:19 停用依輸出先後推算的影音時間補償

- 移除三筆最新影音位置差推算影片補償，以及把落後音訊重標到影片位置的跨軌修正；保留音訊封包節奏處理。
- publish timeline schema=2 標示 observeOnly、各軌歸零策略與第一筆來源時間差；不再將輸出位置差當作內容同步判斷。
- 新增跨軌回呼順序與停頓測試；Swift 語法及差異檢查通過，Apple CI／實機待驗收。
- 共同原點與影格跨階段追蹤尚待設計，詳見 Docs/AV_TIMESTAMP_ALIGNMENT.md。

## 2026.10.21 13:42 分離 iOS CI 建置與測試逾時

- 修正冷建置與測試共用 660 秒導致 SDK 編譯遭中斷：建置限時 1500 秒，測試每次限時 660 秒；job 預留 65 分鐘。
- build-for-testing 成功後才執行 test-without-building；runner 啟動重試沿用同一份產物。
- 保存建置／測試各自日誌與 xcresult，摘要標示失敗階段，每 30 秒顯示執行進度。
- 8 個 Python 測試通過；Xcode 分階段執行及 artifact 上傳待 CI 驗收。

## 2026.10.21 00:19 改善 iOS 測試 runner 啟動與摘要

- 兩個 iOS 測試 job 改用共用執行器，明確匹配 runtime 與專用模擬器 UDID，等待開機完成並限制命令執行時間。
- 只對 runner 連線前卡住且沒有測試失敗的情況重試一次；保留各次日誌／xcresult、裝置狀態與退出碼。
- 摘要區分 runner／環境失敗與編譯錯誤，修正 Errors (0) 無法解釋測試啟動失敗的問題。
- 7 個 Python 測試通過並加入 CI；實際模擬器執行待 CI 驗收。fastlane 依賴與 Fastfile 未修改。
- 操作與 artifact 說明見 Docs/CI_IOS_TEST_RUNNER.md。

## 2026.10.20 22:26 修正影片停頓後 RTMP 時間軸被縮短

- 影片封裝明確啟用 preserveForwardGaps，保留真實向前間隔，不再將超過 2 秒的間隔替換成上一幀時長；修正 log-59 兩次停頓累積約 7 秒時間偏差的來源。
- 音訊 preferredDelta 與既有回退策略保持原行為。影片無效或超出 RTMP UInt32 毫秒範圍的時間回傳零並警告，保留原基準。
- 新增連續長間隔、extended timestamp 差值與無效時間恢復測試；保留舊策略診斷測試作為對照。
- 本機以正式演算法驗證連續停頓、長間隔、無效值及 1000 筆 AAC 節奏，並通過 Swift 語法檢查；Apple CI 與 SRS 實機播放同步仍待驗收。
- 本修正不產生缺失畫面，也不判定遊戲／擷取服務停頓原因；真正的來源時鐘重設仍需跨軌協調處理，不能單憑間隔長度推定。

## 2026.10.20 19:02 清理 socket 與編碼診斷測試編譯警告

- 移除 socket drain 的 actor 隔離 Task 內同步呼叫多餘的 await。
- 將編碼診斷測試的 CMBlockBuffer 解包獨立成敘述，保留非空檢查，避免 CoreMedia 呼叫參數內的 require 巨集警告。
- Swift 語法與差異檢查通過；Apple SDK 警告清除結果待 CI 確認。

## 2026.10.20 16:46 心跳改為接收進展優先與連續失敗判定

- 接收位元組增加時立即取消待回應探測並清除連續未回應次數，包含探測間隔期間；計數倒退不當作存活證據。
- 曾回 pong 的對端須連續達到 maxUnansweredProbes（預設 3）次無回應才重連，避免單次 5 秒逾時就關閉。未回過 pong 的對端仍採停用 pong 判死的相容策略。
- 保留 20 秒探測間隔及每次 5 秒等待；若期間均無接收，首次漏回應到第三次判定約相隔 40 秒。重連會重設計數。
- 8 組純 Foundation 心跳案例本機執行通過，包含連續失敗、探測間接收恢復、pong 與不支援 pong；Apple 整合測試待 CI。
- 尚未追蹤逐 ping socket 完成，等待仍由探測入列開始；影片時間戳演算法未修改。

## 2026.10.20 16:37 補強 RTMP 心跳斷流診斷與時間戳重現測試

- `RTMPKeepAlive` 新增決策快照：探測編號、等待時間、pong 支援狀態、探測時與目前的接收計數，以及未回應探測次數；在逾時決策清除 pending 前保存依據。
- `RTMPConnection` 於心跳探測入列與逾時記錄 socket 待送／完成／失敗量、批次數、連線世代與最近觀測到接收量增加的時間；等待診斷快照後再次核對世代與連線狀態，避免關閉已替換的連線。
- 探測入列不代表 ping 已傳送完成；socket 累計完成量也不代表伺服器收到或解碼。本批未加入逐 ping 完成追蹤，心跳間隔與逾時策略保持原設定。
- 新增心跳逾時快照測試，並重現 log-58 中影片約 3.466 秒間隔被截限、來源與產生時間相差超過 3.4 秒的診斷案例；測試確認能揭露時間縮短，不認定目前截限策略正確。
- 驗證：本機純 Foundation 心跳驗證與 Swift 語法檢查通過；Apple SDK 測試待 Xcode CI。時間戳演算法未修改，斷流根因仍需對照伺服器日誌；主 App 需在底層發布後更新套件鎖定。

## 2026.10.19 22:13 實際編碼輸出格式診斷入口

- 新增 RTMPStream.encodingDiagnostics()：由有效壓縮樣本更新影片／音訊格式、格式變更與最後輸出時間、樣本／packet／payload 累計。
- 沿用發布世代隔離與清空；只保存格式描述及純量，不保留媒體 buffer，不改編碼與傳送策略。
- 缺少色彩附件保持 nil；H.264 有 avcC 時讀取 profile／compatibility／level，其他格式不推定。
- 補中文 DocC 與合成樣本、格式變更、世代重設、空 buffer 測試；Apple SDK 測試待 CI。

## 2026.10.18 02:00 時間戳診斷補強

- 新增低頻 publish timeline：保留封裝前來源時間、重標時間、產生的 RTMP 累計時間與長間隔／回退／修正計數。
- 更正 updatedAt 與音訊 resync 的註釋，明確區分時間重標與音訊內容處理；不改變既有同步決策。
- 補充診斷文件及時間跳變、重標、重置與輸出不變的回歸測試；純 Swift 60,000 次修改前後 delta 比較一致；Apple SDK 測試需在 CI 執行。

## 2026.10.15 21:44 修正整數解碼指標生命週期與 RTMP 發布診斷

- HaishinKit 與 MoQTHaishinKit 的整數複製改在 Data.withUnsafeBytes 有效閉包內完成，避免短 Data 解碼讀取失效指標。
- Set Chunk Size 原始四位元組獨立記錄；零值、超出支援上限及錯誤長度明確關閉，不再靜默截斷數值。
- 診斷延伸至 createStream／發布啟動，維持每連線 192 筆上限；命令逾時包含解析進度與 socket 傳送統計，不含金鑰。
- 新增短 Data、切片與分段控制訊息回歸測試。Restream 恢復與否仍待主 App 更新套件後實測。

## 2026.10.12 10:18 修正 RTMP 關閉死鎖：drain() 改為有界等待

**檔案**：

- `RTMPHaishinKit/Sources/RTMP/RTMPSocket.swift`
- `RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift`
- `RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

### 動機

ScreenCaptureKit 推流在「App 進背景再回來（無 PiP 保活）」後。

手動停止會卡在「正在停止」永不復原。實機日誌顯示停止流程卡在 `rtmp.close.begin`，且先前連線已因 `recvLoopEnded` 嘗試關閉、卻沒有走到 `state = disconnected`。

### 內容

- **根因**：`RTMPConnection.close()` 的 `await socket?.drain()` 會一直等 `drainWaiters.finish()`，而唯一的釋放者是排在它**之後**的 `socket?.close()`

  連線若已死透（暫停後 socket 被系統拆掉），最後一次送出完成不會回報、`didSendChunk` 不觸發 → `drain()` 與 `close()` 互等，永久卡死，連線關不掉、上層停止也跟著卡住。

- **修正**：`RTMPSocket.drain()` 改為**有界**（預設 2 秒）——逾時後自行釋放等待者並記錄 `Socket drain timed out`，讓 `close()` 得以繼續收尾。
- **診斷**：`RTMPConnection.close()`、`RTMPStream.close()` / `deleteStream()` / `finishOutputConsumer()`

  加入步驟日誌（`Close step:` / `Stream.close step:` / `deleteStream step:` / `finishOutputConsumer step:`），下次若仍卡住可直接看出卡在哪一個 await。

## 2026.10.11 08:54 開發索引：近期改動改為可展開檢視 diff

**檔案**：

- `Tools/changelog/devindex.py`
- `Tools/changelog/assets/dev.js`
- `Tools/changelog/assets/dev.css`
- `Tools/changelog/assets/dev.html`
- `Tools/changelog/assets/theme.css`
- `Tools/changelog/assets/file.css`
- `Tools/README.md`

### 動機

「近期改動」分頁原本只把 `git log -20 --name-only` 的原始字串塞進一個 `<pre>`，只能看到改了哪些檔名，看不到差異，也無法點選。

### 內容

- 後端：`commits` 由原始字串改為結構化 `[{hash,date,subject,files}]`（`%x1e`／`%x1f` 分隔，避免標題含符號時解析歧義）；
- 新增 `GET /development/diff?repo=&hash=[&path=]`（`worktree=1` 看 `git diff HEAD`）
- 路徑擋絕對／`..`／開頭 `-`、rev 限 hex、回應上限 400KB 截斷。
- 前端：每筆提交為可展開卡片（hash＋短時間一列、標題獨立換行一列）；點標題 lazy 載入整段 patch、點檔名只取該檔差異；新增「檢視工作區差異」鈕；diff 逐行語法上色並以 `+`／`-` 綠紅底色呈現。
- 共用：`.tok-*` 語法色由 `file.css` 移到 `theme.css`（避免重複），`dev.html` 載入 `highlight.js`。

### 驗證

本機臨時伺服器＋瀏覽器端到端：20 張卡片、UTF-8 標題、展開／收合、單檔與工作區 diff、語法上色 token 與版面皆確認；`node --check`、`python -m py_compile` 通過。

---

## 2026.10.07 04:14 修正重複 drain 覆蓋等待者造成 continuation 洩漏

- 完整 CI 日誌確認 waiting S0S1 已正常 requestTimedOut；失敗來自伺服器收包前置條件。
- RTMPSocket 原先單一 drain continuation 被後續呼叫覆蓋，改為等待者集合；送完或 close 時全部完成，重複 close 不重複 resume。
- 增加不依賴 TCP 的雙等待者回歸測試；模擬器六百秒收集診斷逾時的成因尚不能直接歸因於此。

## 2026.10.07 04:11 CI 摘要保留 Swift Testing 失敗原因

- 保留 issue 後最多四十行診斷內容，避免握手測試僅顯示 Expectation 而遺失原始錯誤。
- 整場結果與 issue 不再計為額外失敗測試；XCTest 零測試明確與 Swift Testing 分開。
- S0S1 測試移除「沉默伺服器必須讀完 C0C1」的額外前置條件，改用客戶端進入握手的時間；保留錯誤型別、耗時及階段日誌斷言。S2 仍要求收到 C2。
- 原始錯誤尚未取得，不能斷言 TCP 或正式逾時實作無問題；修正後仍需 Apple CI 驗證。

## 2026.10.07 03:50 強化握手逾時整合測試的階段證據

- 等待 listener ready，讀完整 C0C1 後才回 S0S1，並以收到 C2 證明進入等 S2 階段。
- 移除固定 300ms 日誌等待與從 TCP 起算的四秒上限；改以階段事件起算並等待目標日誌，保留寬鬆但可識別錯誤 timeout 的界線。
- 保留兩個回歸情境、原始錯誤與伺服器證據，序列執行並完整取消連線回呼。
- 未改動正式握手邏輯；Windows 僅語法檢查，是否解決 CI 失敗仍需 Apple Network 環境重跑確認。

## 2026.10.07 03:23 文件首頁加入社群與直播入口

- 根首頁導覽新增社群交流定位，提供 Discord 群與 Twitch 開發／日常／遊戲直播連結。
- 保留目前五個公開模組與 checkout 版本資訊；網站更新待 DocC 部署。

本文件記錄相較於上游 [HaishinKit/HaishinKit.swift](https://github.com/HaishinKit/HaishinKit.swift) 的所有修正與增強。

---

## 2026.10.07 01:34 RTMP 握手分階段逾時（P1）

**檔案**：

- `RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift`
- `RTMPHaishinKit/Tests/RTMP/RTMPConnectionHandshakeTimeoutTests.swift`
- `Docs/TODO.md`

### 動機

CHANGES #56a 只有整體 connect 逾時，無法區分卡在哪一階段、錯誤也無階段名，對診斷與調參不夠精確。

### 內容

RTMPConnection 改為依狀態分階段逾時：等 S0S1／等 S2 用 handshakeTimeout（預設 10s），等 connect 回應用 timeout；每次狀態前進以遞增 token 重裝，逾時訊息與診斷帶 sta
ge 名（always）；close() 使計時器失效。

### 驗證

新增 RTMPConnectionHandshakeTimeoutTests（NWListener 卡在 S0S1／S2，斷言逾時時間與階段名）；swiftc -parse 通過；macOS／iOS 實機待驗（Windows 無法跑 N
etwork.framework）。

---

## 2026.10.07 01:07 新增開發索引（Tools/changelog 套件 + dev_index.py）

**檔案**：

- `Tools/dev_index.py`
- `Tools/changelog/devindex.py`
- `Tools/changelog/assets.py`
- `Tools/changelog/assets/`
- `Tools/change_log.py`
- `Tools/README.md`

### 動機

變更歷史之外，需要在本機追蹤近期新增 API 與快速查代碼；參考並移植 ReplyKit 的 changelog 模組設計。

### 內容

新增 `Tools/changelog`（devindex 掃描 Swift 宣告含多行簽名與 `///`、文件、近 20 筆 commit、
`Package.resolved`；assets 前端）與 `Tools/dev_index.py`（預設 8711）；`change_log.py` 於
`/development` 與 `/assets/*` 轉交，標題列加連結。

### 驗證

py_compile；Playwright 實測 /development 3668 符號、搜尋、鎖定套件、檔案檢視（1278 行 + Swift 上色）、CHANGES.md 排版檢視；console 0 error。

---

## 2026.10.07 00:55 DocC：納入 5 個模組、公開文件遷入 catalog 並中文化

**檔案**：

- `.github/workflows/docc.yml`
- `Scripts/build_docc_home.py`
- `Scripts/docc_home.html`
- `HaishinKit/Sources/Docs.docc/`
- `RTMPHaishinKit/Sources/Docs.docc/`
- `Docs/README.md`

### 動機

DocC 站台原本只建 2 個模組，公開文件又散在 repo 根 Docs/、未進站台。

### 內容

DocC 建置擴為 5 模組；5 個 index.md 中文化；23 篇公開面向文件自 Docs/ 遷入各模組 .docc 並以 <doc:> 關聯。

### 關聯

同模組用 <doc:>；跨模組或目標仍在 Docs 者用 GitHub URL。合併 VIDEO_PIPELINE_API 入 VideoPipelineDiagnostics。

### 修正

修 2 處過時範例：SRT 發布移除未定義的 audioPlayer；RTC Session 的 SessionBuilderFactory→StreamSessionBuilderFactory。

### 驗證

test_docc_home.py、docc.yml YAML、全部 index 與移入檔 markdownlint 0；CI docc job 待實機驗證。

---

## 2026.10.06 22:49 補齊影片診斷事件與可用狀態文件

- 將 VideoPipelineEvent 的 22 個 case 與 Availability 的 3 個 case 分別宣告，逐項補上中文觸發條件及限制。
- 保留所有 case 名稱與 rawValue；新增 DocC 型別連結與註釋關聯規則。

---

## 2026.10.06 22:44 補齊影片管線診斷欄位文件

- 為 VideoPipelineSnapshot 與相關佇列、事件快照補上中文欄位、單位、nil 與生命週期說明。
- 新增 DocC 階段對照及取得範例，區分 Mixer、編碼、RTMP 入列與 socket 完成。
- 僅修改註釋與文件，未更動執行邏輯；線上更新待下一次部署。

---

## 2026.10.06 22:39 改善 API 文件首頁與核心診斷中文說明

- 首頁改為響應式雙模組卡片，顯示 checkout SHA、ref、標籤、UTC 時間與 CI 連結。
- 發布前檢查模組輸出，產生 build-info.json 並保留 revision.txt。
- 中文化九份核心診斷、網路及狀態文件，修正區塊、樣本、位元組與速率的說明；可執行程式碼未變。
- 原 DocC 網站已由使用者確認有效；新版首頁視覺與部署仍待驗收。

詳見 [中文化範圍與首頁維護](Docs/DOCUMENTATION_CHINESE.md)。

---

## 2026.10.06 22:03 DocC 保留版本與失敗建置證據

- 獨立上傳 revision、manifest、解析前後鎖定檔、工具鏈及模組建置日誌。
- 失敗仍嘗試上傳診斷，pipefail 保留失敗狀態；僅成功建置可部署 Pages。
- 加入 Package.resolved 的文件建置觸發條件。首次 CI 實跑仍待確認。

---

## 2026.10.06 21:52 傳送完成計數與文件入口

- 修正 totalBytesOut 只累計本機無錯誤完成批次；失敗時先關閉，不再續送下一批。
- 新增 RTMPConnection.transportDiagnostics() 公開快照與連線世代隔離。
- 新增 HaishinKit／RTMPHaishinKit DocC 目錄及 GitHub Pages workflow。
- Swift 語法檢查通過；Apple SDK 建置、重連／錯誤傳送與首次 DocC 部署待驗證。

詳見 [傳送診斷](RTMPHaishinKit/Sources/Docs.docc/RTMP_TRANSPORT_DIAGNOSTICS.md)。

---

詳見 [傳送診斷](Docs/RTMP_TRANSPORT_DIAGNOSTICS.md)。

## 2026.10.05 22:01 自動產生 kHaishinKitRevision（SwiftPM build tool plugin）

**檔案**：

- `Plugins/RevisionTool/main.swift`
- `Plugins/HaishinKitRevisionPlugin/plugin.swift`
- `Package.swift`
- `HaishinKit/Sources/Util/Constants.swift`

### 動機

原本是手動常數，會與實際 HEAD 漂移（App log 曾顯示舊值）；Docs 宣稱的 CI 自動流程並不存在。

### 實作

SwiftPM build tool plugin：RevisionTool 跑 git rev-parse --short HEAD，HaishinKitRevisionPlugin 產生常數並掛到 HaishinKit target。

### 驗證

dump-package 通過；Windows 實編 RevisionTool 輸出與 HEAD 相符；macOS build 待實機。

---

## 2026.10.05 21:37 新增 CHANGES.md 管理工具 change_log.py（網頁 GUI + CLI）

**檔案**：

- `Tools/change_log.py`
- `Tools/change_log.cmd`
- `Tools/README.md`

### 動機

CHANGES.md 已 60+ 條、手改易出格式錯；需要可搜尋/新增/編輯/刪除的本機工具，且能在 Windows 上維護。

### 實作

- 零依賴 Python；解析 `## 編號.` 條目（圍籬 / HTML 註解感知）。
- 自動取下一編號；可選 `**時間**`（預設當前系統時間）。
- 自由小節自動接 `a / b / c`；多檔輸出「一行一檔」避免 MD013。
- GUI：搜尋、檢視（含 GitHub alerts）、新增、編輯原始碼、刪除。
- CLI：`serve` / `add` / `list` / `show`。
- 存檔以獨立 `/api/lint` 非阻塞跑 markdownlint（修 MD032、報 MD018）。

### 驗證

Playwright 實測載入/搜尋/新增/編輯/刪除/lint 全通過；存檔 5ms（原本同步 markdownlint 約 1.65s）。

---

## 2026.10.05 19:45 測試審計：抽 MixClockAdvance 純決策、補 RTMPTimestamp 缺漏、刪除過時的 verify-ts

**檔案**：`HaishinKit/Sources/Mixer/MixClockAdvance.swift`（新）、
`HaishinKit/Sources/Mixer/AudioMixerByMultiTrack.swift`、
`HaishinKit/Tests/Mixer/MixClockAdvanceTests.swift`（新）、
`RTMPHaishinKit/Tests/RTMP/RTMPTimestampTests.swift`、
`.cortexkit/verify-mixer-clock.swift`（改寫）、`.cortexkit/verify-ts.swift`（刪除）

### 診斷（逐一比對 XCTest 與 `.cortexkit/verify-*.swift`）

- `verify-ts.swift` 是**過時 mirror**：只重寫了舊的 preferredDelta 邏輯，缺真碼
  的 drift 修正（tolerance 80ms / max correction 5ms / ratio 0.1），案例會過但
  抓不到 drift 修正的 regression。
- **混音時鐘 fallback（main 靜默 → 其他軌推進）完全沒有真 XCTest**，只有 mirror
  腳本；且 `AudioMixerByMultiTrackTests` 把 `outputs.count` 斷言註解掉了
  （非同步 AU render 不穩），所以直接寫真測試會 flaky。
- `RTMPTimestampTests` 缺 `allowJump` 分支（真碼 `RTMPTimestamp.swift:61-62` 過去
  沒有任何測試傳過 `allowJump`）、缺 48k AAC preferredDelta 的 21/21/22 節奏。

### 修正

- 新增 `MixClockAdvance.shouldAdvance(track:mainTrack:mainLastOutputPosition:position:)`
  純決策（Foundation-only）；`AudioMixerByMultiTrack.track(_:didOutput:)` 改呼叫
  它，**行為不變**。決策抽離後即可確定性單元測試，也能在非 Apple 平台驗證。
- 新增 `MixClockAdvanceTests`（main 驅動 / main 從未輸出 → 其他軌接手 / main 落後
  → 推進 / 同位置或領先 → 不推進）。
- `RTMPTimestampTests` 補：48k AAC preferredDelta（抖動來源壓成 21/21/22）、
  preferredDelta nil 的來源 20/20/37 簽名、allowJump 大幅前跳分支。
- 刪除 `.cortexkit/verify-ts.swift`（XCTest 已覆蓋其情境且已過時）。
- `.cortexkit/verify-mixer-clock.swift` 改寫成編譯**真實** `MixClockAdvance.swift`
  （不再是 mirror）。

### 驗證

- `swiftc` 實編 `verify-mixer-clock` 全過。
- 全部改動 `swiftc -parse` 通過；macOS `swift test` 待實機。

---

## 2026.10.05 19:31 修正 RTMP 重連：S2 之後同段資料被丟棄導致 connect 永不 resolve

**檔案**：`RTMPHaishinKit/Sources/RTMP/RTMPHandshake.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPSocket.swift`、
`RTMPHaishinKit/Tests/RTMP/RTMPHandshakeTests.swift`（新）、
`.cortexkit/verify-handshake.swift`（新）、
`HaishinKit/Sources/Util/Constants.swift`

### 診斷

重連 log：TCP 與 RTMP 握手都完成（`handshakeDone`），之後閒置約 4 秒伺服器才
關閉，本機合成 `requestFailed(response: NetConnection.Connect.Failed error: )`
（訊息空白，無伺服器狀態可讀）。

根因：`RTMPHandshake` 有兩種不一致的消費語意——`c2packet()` 用
`removeSubrange` 移除 S0+S1，但 S2 只用「buffered 數量」判斷、**從不移除**；
而 `RTMPConnection.listen` 的 `.ackSent` 轉到 `.handshakeDone` 後用的是
**另一個** buffer。於是任何與 S2 同一段 TCP read 抵達的位元組（伺服器緊接送出
的 SetChunkSize / WindowAckSize / SetPeerBandwidth，或與 S2 合併的 connect
`_result`）都被靜默丟棄，connect continuation 永不 resume；伺服器等不到
createStream/publish，數秒後關閉連線，recv loop EOF → `close()` 對 pending
operation 回填**合成的** Connect.Failed，病因被掩蓋。

### 修正

- `RTMPHandshake` 收斂成單一權威消費點：`takeTrailing()` 一次回傳並移除「S2
  之後」的 RTMP 位元組；`c2packet()` 不再有移除副作用；新增 `handshakeSize`。
  移除 `import HaishinKit`（僅依賴 Foundation，可離線驗證）。
- `RTMPConnection.listen` 由「遞迴 `listen(.init())`」改為迴圈狀態機，並抽出
  `handleChunks(_:)`；握手完成時把 `takeTrailing()` 的位元組交給 chunk parser，
  同段資料不再遺失。
- `RTMPSocket` 新增 `didEndStream`（乾淨 EOF，`content == nil`）並留下日誌；
  `close()` 在未連線階段以真正的底層原因回填 pending operation
  （`.socketErrorOccurred(NWError / .endOfStream)`），不再合成空白 Connect.Failed。
- `kHaishinKitRevision` 更新為 `d1af6c54`（原 `3481fce` 與 HEAD 不符，log 會誤導）。

### 驗證

- `.cortexkit/verify-handshake.swift`（swiftc，非 Apple 平台）：全數通過，含
  「S0S1 + S2 + trailing 同段」與「跨 read」「逐 byte」等回歸。
- `RTMPHaishinKitTests/RTMPHandshakeTests.swift`：同一組案例的 swift-testing 版本。
- Apple SDK 編譯與實機重連仍待於 macOS 驗證（Windows 環境只能 `swiftc -parse`）。

---

## 2026.09.29 23:16 更新過時的 OutgoingStream buffer count 測試 + SRT 邊界夾限 + CI 日誌 ANSI

**檔案**：`HaishinKit/Tests/Stream/OutgoingStreamTests.swift`、
`HaishinKit/Sources/Stream/OutgoingStream.swift`、
`SRTHaishinKit/Sources/SRT/SRTStream.swift`、
`.github/workflows/swift-tests.yml`

### 診斷

`computeVideoInputBufferCountsLocked` 早先是 `max(1, min(30, …))`，`OutgoingStreamTests`
在 `73231cd0` 依此寫下「夾在 [1, 30]」。`24c0e34d` 把自動模式改成純估量
（`max(0, …)`、不再夾限），測試沒同步更新 → HaishinKit iOS 測試紅燈
（8x8 → 163840、100000×100000 → 0）。亦即**程式是刻意改的、測試過時**。

### 修正

- 測試改為驗證純估量語意：1920x1080 → 5、1280x720 → 11、8x8 → 163840、
  100000×100000 → 0（移除 `[1, 30]` 假設）。
- `videoInputBufferCounts` 註解改為明示「自動模式為未夾限估量」。
- 唯一需要有效容量的消費端是 `SRTStream`（`.bufferingNewest`）：改在該邊界
  `max(1, outgoing.videoInputBufferCounts)` 自我夾限（`0` 會丟棄所有視訊影格）。

### CI：避免 ANSI 色碼污染日誌摘要

`colorize-test-log.sh` 原本在 `tee` **之前**，把 ANSI 色碼一併寫進落盤日誌，於是
`failures.md`／Step Summary 內的 `\033[31m` 在不渲染 ANSI 的地方顯示成 `�[31m`
（看似亂碼）。改為先 `tee` 落盤（乾淨原文）、再 `| colorize`（僅終端上色），
三個測試 job 同步調整。

---

## 2026.09.29 23:09 修正 RTMP video composition time 在 A/V 補償下變成負值（無畫面）

**檔案**：`RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPVideoCompositionTime.swift`（新）、
`RTMPHaishinKit/Sources/RTMP/RTMPFoundation.swift`、
`RTMPHaishinKit/Tests/RTMP/RTMPVideoCompositionTimeTests.swift`（新）、
`Docs/RTMP_COMPOSITION_TIME.md`（新）、`.cortexkit/verify-cts.swift`

### 診斷

串流在 wire 上每個 video frame 的 FLV composition time（CTS）都是 **−134/−135ms**，
但 H.264 以 IPPP（`has_b_frames == 0`）輸出，CTS 本應為 0。VLC/ffmpeg 持續噴
`Invalid timestamps stream=1, pts=..., dts=...`。在 mpegts.js 低延遲設定
（`isLive + liveBufferLatencyChasing + enableStashBuffer:false`）下，`pts < dts` 的
視訊樣本被全部丟棄 → MSE 無 buffer、`readyState` 卡在 `HAVE_METADATA`，連線活著卻
**完全沒有畫面**。

根因在 `RTMPStream.append(_:)`：#57 附近的 A/V 偏移自動補償只把 `avOffsetCompensation`
加進 DTS 時間軸，但 CTS 的「無 decodeTimeStamp」分支用**未補償**的
`presentationTimeStamp` 去減**已補償**的 `videoTimestamp.updatedAt`，得
`CTS = PTS − (PTS + comp) = −comp`。且補償在此公式下自我抵銷
（`wire PTS = (PTS+comp) + (−comp) = PTS`），呈現時間沒有真正位移。

### 修正

把 CTS 的計算抽成純函式
`RTMPVideoCompositionTime.offset(hasValidDecodeTimeStamp:presentationTime:decodeTime:ctsOffset:)`，
`RTMPStream.append` 與 `CMSampleBuffer.getCompositionTime` 都改用它。契約是**保證 ≥ 0**：
無重排（無 decodeTimeStamp）一律回 0；有重排才回 `PTS − DTS + ctsOffset`（clamp 0）。
A/V 補償只作用在 wire DTS/PTS，不再混入 CTS。修正後補償也才真正讓
`wire PTS = sourcePTS + comp` 生效。

### 效果 / 驗證

- 單元測試 `RTMPVideoCompositionTimeTests`（Swift Testing）：無重排恆為 0（含來源
  PTS/DTS 分歧的情況）、有重排為 `PTS−DTS+offset`、負值 clamp 0、掃描網格恆非負。
- `.cortexkit/verify-cts.swift` 搭配**真實原始碼**編譯執行：重現舊公式 −comp，並驗證
  新函式恆為 0 且 `wire PTS = sourcePTS + comp`，全數 PASS。
- 實測同一段 wire bytes（只改 CTS 三個位元組、同一播放設定）：修正前
  `buffered=null / readyState=1`（無畫面），修正後 `buffered=2.118s / readyState=2`
  （可播）。詳見 `Docs/RTMP_COMPOSITION_TIME.md`。

---

## 2026.09.17 18:13 CI：新增 Thread Sanitizer job

**檔案**：`.github/workflows/swift-tests.yml`

新增 `haishinkit-tsan` job，以 matrix 同時跑 **macOS 與 iOS Simulator**（與既有測試
矩陣一致）：
`xcodebuild test -enableThreadSanitizer YES -only-testing:HaishinKitTests/OutgoingStreamTests`，
驗證 CHANGES #57a 的鎖在併發下沒有 data race。範圍刻意限縮在 `OutgoingStreamTests`，
避免既有的無關 race 讓 job 恆紅；job 內另加「filter 沒匹配到測試就失敗」的守門，
避免 filter 打錯造成「0 個測試卻綠燈」的假陽性。

---

## 2026.09.17 18:08 OutgoingStream 執行緒安全 + keepalive 純型別化與測試

**檔案**：`HaishinKit/Sources/Stream/OutgoingStream.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPKeepAlive.swift`（新）、
`RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift`、
`HaishinKit/Tests/Stream/OutgoingStreamTests.swift`（新）、
`RTMPHaishinKit/Tests/RTMP/RTMPKeepAliveTests.swift`（新）、
`.cortexkit/verify-keepalive.swift`（新）

### OutgoingStream 加鎖（消除 data race）

**診斷**：`OutgoingStream` 是 `@unchecked Sendable` 但**沒有任何鎖**，可變狀態被擷取 /
mixer 執行緒（`append`）與 stream actor（`videoSettings` / `setVideoInputBufferCounts`
/ `prepareVideoInputStream` / `start/stopRunning`）同時讀寫；`_videoInputStream` 的
check-then-act 惰性建立可產生重複 stream。`VideoCodec` 本身也無鎖（對比 `AudioCodec`）。

**修正**：加 `NSRecursiveLock`（惰性建立會在 `AsyncStream` init 內設定 continuation，
且 `videoSettings` 重算會讀其他鎖內狀態，需可重入）；所有可變狀態與對
`VideoCodec`/`AudioCodec` 的存取都在鎖內；`yield` 移到鎖外。

**測試**：`OutgoingStreamTests`（自動計算、覆寫/還原、併發存取 smoke；Apple 端建議
配 Thread Sanitizer）。

### keepalive 抽成純型別 `RTMPKeepAlive` + 測試

**修正**：把 #56b 的 keepalive 狀態機從 `RTMPConnection` 抽成 Foundation-only 的
`RTMPKeepAlive`（`tick(now:inboundBytes:) -> Decision`、`onPong()`、`reset(now:)`），
`RTMPConnection` 只負責驅動與執行決策。可單元測試、不依賴 AVFoundation。

**測試**：`RTMPKeepAliveTests`（6 案例）。非 Apple 平台用
`.cortexkit/verify-keepalive.swift` 搭配**真實原始碼**以 swiftc 編譯執行——已全數
通過，並在過程中抓到「停用 pong 偵測後仍重複回報 `.disablePongDetection`」的 bug 並
修正。

---

## 2026.09.17 18:00 連線診斷強化：connect/handshake 逾時、keepalive ping、onLog always 通道

**檔案**：`RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPSocket.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPLogEvent.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`、
`HaishinKit/Sources/Stream/OutgoingStream.swift`、
`SRTHaishinKit/Sources/SRT/SRTStream.swift`、
`RTCHaishinKit/Sources/RTC/RTCStream.swift`

### connect/handshake 整體逾時（`timeout` 終於生效）

**診斷**：`RTMPSocket.connect` 的 15s timeout 只保護 TCP-connect 的 continuation；
`.ready` 時就 resume+nil，timer 立刻返回。之後等 S0S1/S2 的 RTMP 握手、以及 connect
command 的 `_result` **完全沒有逾時**——server 若接受 TCP 卻卡住握手，會一直 hang
（log-40 觀察到每次重連卡 ~32s 才失敗）。另外 `RTMPConnection.timeout` 宣告了卻從未
被使用（死設定）。

**修正**：在 `performConnect` 註冊 connect operation 後，啟動一個以 `timeout`
（預設 15s）為期的計時器；到期且該 connect 仍未完成 → 以 `requestTimedOut` resume 並
`close()`（走既有重連路徑）。用 `connectGeneration` token 防止舊 attempt 的計時器拆掉
新 attempt。

### Keepalive ping/pong（NAT 60s idle + 閒置死線偵測）

**診斷**：idle 的 TCP flow 可能被 NAT/carrier 在 ~60s 回收；純 video VFR 靜止 + 無持續
音軌時，客戶端可能數十秒不送任何位元組。原本也沒有任何 client 主動探測。

**修正**：連線成功後啟動 1s tick 的 keepalive loop，每 `keepAliveInterval`（預設 20s）
送 RTMP User Control PingRequest（保留 NAT 路徑）。收到 PongResponse →
`pongSupported = true`（正向存活訊號）；送出 ping 後 `keepAlivePongTimeout`（預設 5s）
內無 pong → force close socket 走重連。連續 `maxUnansweredPings`（預設 3）次無 pong →
判定 server 不回應 ping，**停用 pong 死線判定但持續送 ping**（不誤殺）。與
CHANGES #55c 的 queue-based watchdog 互補：idle 時佇列為空、watchdog 不計，
改由 pong 判定；active stall 仍由 watchdog 判定。

### onLog `always` 通道（production `.warn` 仍拿得到斷線劇本）

**診斷**：`minimumLogLevel` 同時 gate 了 trace/debug 火管與連線生命週期/故障事件。
production 用 `.warn` 時，`State:`、`TCP connecting/connected`、`S0S1`、
`Reconnecting in`、socket ready/close 等全被濾掉，遠端無法分析斷線。

**修正**：`RTMPLogEvent` 新增 `always`；`RTMPConnection.log(..., always:)` 與
socket→connection 的轉送都改為 `always || severity >= minimumLogLevel`。標記為 always
的是低頻、必要的生命週期/故障事件（連線狀態轉移、TCP/握手、connect timeout、close、
重連各階段、watchdog、socket ready/waiting/failed/cancelled、doOutput drop、OOM
guard、send drop、publish 啟停）。per-chunk/per-frame 的 trace/debug 仍受
`minimumLogLevel` 控制。

### `videoInputBufferCounts` 自動計算

**診斷**：AsyncStream 的 bufferingPolicy 在建立時固定；`videoInputStream` 又被快取，
因此 `videoSettings` setter 對已存在 stream 的重算是無效的（註解誤導）。且 SRT/RTC 從不
呼叫 `prepareVideoInputStream()`，auto-compute 可能從未執行。`videoInputBufferCounts`
的 didSet 自我賦值 clamp 也依賴 Swift 的重入抑制，易誤解。

**修正**：SRT/RTC 改走 `prepareVideoInputStream()`（SRT 另在建立 mixer consumer stream
前先算一次，讓 policy 拿到正確計數）；移除多餘的 didSet clamp；把「重算只影響下一次
建立 stream」寫進註解。

---

## 2026.09.17 05:21 ABR actor 重入競態、靜態畫面壅塞誤判、watchdog 誤殺閒置來源

**檔案**：`HaishinKit/Sources/Stream/StreamBitRateStrategy.swift`、
`HaishinKit/Sources/Network/NetworkMonitor.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift`、
`HaishinKit/Tests/Stream/StreamBitRateStrategyTests.swift`

### `StreamVideoAdaptiveBitRateStrategy` actor reentrancy

**問題**：`adjustBitrate` 在自己的計數器讀寫之間夾著 `await`（`stream.videoSettings`
/`audioSettings`/`setVideoSettings`）。`stream` 是另一個 actor，這些 await 是
suspension point，actor 因此可重入——下一個事件能在上一個事件寫回計數器前進來：

- `.publishInsufficientBWOccured` 的 `guard insufficientBWCounts == 0` 在
  `await stream.videoSettings` **之前**，而計數器要到寫入後才更新 → 兩個事件可同時
  通過 guard，同一格事件砍兩次 25%（合計 ~44%）。
- `.status` 的 `sufficientBWCounts = 0` 在 `await setVideoSettings` **之後** → 兩個
  事件可同時看到門檻成立，一個健康窗口爬兩格。

**修正**：把決策抽成**同步**的 actor 方法 `decide(_:video:audio:)`（內部無 `await`），
所有計數器 read-modify-write 在其中原子完成；`adjustBitrate` 只負責先 `await` 讀出
settings、呼叫 `decide`、再 `await setVideoSettings`。同一事件不可能被套用兩次。

**測試**：新增「同一壅塞事件併發只套用一次」案例（共 8 案例）。

### NetworkMonitor backlog 門檻加絕對下限

**問題**：backlog 秒數以**實測排空速率**為分母。靜態 / VFR 來源合法地幾乎不產出時，
速率塌到只剩音訊（~16 KB/s），0.75s 只等於 ~12 KB；而 `queueBytesOut` 也包含 peek
出去正在送的 coalesced chunk，於是單一 keyframe 或一個 send chunk 會被讀成「數秒
backlog」→ 健康鏈路被誤判壅塞、砍碼率並把 `provenCeiling`/`restartBitRate` 釘低
（且會自我強化）。CHANGES #54 的「bitrate-invariant」只在來源真的以目標速率產出時成立。

**修正**：新增 `minimumCongestionQueueBytes`（預設 128 KB）。壅塞需同時滿足
`queueBytesOut >= floor` **且** backlog 秒數超標；「佇列連續遞增」的 legacy 觸發也
一併受此下限約束。低於下限的佇列最多只是一個 send round trip，不可能造成有意義延遲。
（低速率下 128 KB = 1s，仍遠優於舊的 512 KB = 4.2s。）

### Liveness watchdog 不再誤殺閒置來源

**問題**：watchdog 假設「audio 永不 shed，正常推流 bytes-out 必持續前進」。這個假設在
**沒有持續輸出音軌的 VFR 螢幕擷取（純 video / 只掛 .audioApp）且畫面全靜止**時不成立：
來源不產幀、RTMP 客戶端也沒有 keepalive ping，兩個位元組計數一起凍結 → 8s 後
force close socket → 重連，健康鏈路被斷開。

**修正**：只有當 socket 送佇列非空（`backpressureSignal.queueBytesCurrent > 0`）時才把
該區間計為 silent。佇列非空代表「有資料送不出去」，才是真正的半開連線徵狀；來源閒置
時佇列為 0，不計入、不誤殺。來源恢復產出後偵測能力不變。

---

## 2026.09.12 04:26 NetworkMonitor 佇列壅塞門檻改為 backlog 時間正規化

**檔案**：`HaishinKit/Sources/Network/NetworkMonitor.swift`

**問題**：壅塞觸發用絕對值 512KB。同樣的位元組數在不同碼率代表完全不同的延遲
（512KB ≈ 5.5 Mbps 下 0.76s、1 Mbps 下 4.2s），導致低碼率串流要積到數秒延遲才被
判定壅塞，高碼率卻在不到 0.5 秒就被判，策略行為不一致。

**修正**：

- 門檻由 `maxQueueBytesThreshold`（bytes）改為 `maxQueueBacklogSeconds`（秒，預設
  **0.75**）。
- 每次採樣以 `queueBytesOut / max(currentBytesOutPerSecond, 1)` 計算 backlog 秒數，
  再與門檻比較。以**實測排空速率**（EMA）為分母，零額外 plumbing，且能自然區分
  真壅塞與 VBR 大 keyframe 的短暫 burst（後者排空快、backlog 秒數小，不誤觸）。
- 「連續 2 次採樣超標」與「佇列連續遞增」兩個觸發條件不變。

**效果**：壅塞在不同碼率下代表相同的增加延遲（約 0.75s）。

---

## 2026.09.12 04:26 StreamVideoAdaptiveBitRateStrategy 降速後永久釘死的修正

**檔案**：`HaishinKit/Sources/Stream/StreamBitRateStrategy.swift`、
`HaishinKit/Tests/Stream/StreamBitRateStrategyTests.swift`（新增）

**問題**：`lastStableBitRate` 一個變數同時被當成「`.reset` 的安全復原值」與「回升天花板」。
降速時它被設成**降完之後的低值**，而回升天花板又取 `lastStableBitRate + max/5`；且爬升
路徑不再更新它。結果一次壅塞降到地板後，天花板只剩 `地板 + max/5`，bitrate 永久卡在
`max × 2/5`（max=5.5M 時卡在 2.2M），再也回不到 max。這正是 log 中
`bitRate change from 1100000 to 2200000` 後就不再上升的原因。

**修正**：

- 拆開兩個語意：`restartBitRate`（僅供 `.reset`）與 `provenCeiling`（回升天花板）。
- `.status` 每次成功撐過一個健康窗口就把 `provenCeiling` 提升到當前值，天花板 =
  `provenCeiling + max/5`。目標因此能逐格自我證明爬回 max，同時仍維持「一次一步」、
  不瞬間彈回 max（保留 CHANGES #21 的防 VBR burst 意圖）。
- `.publishInsufficientBWOccured` 的降幅加上界 `maximumDecreasePercentage = 25`：單次
  事件最多降 25%（AIMD 有界乘法遞減），一次網路抖動只掉一格，持續壅塞才逐格降到地板。
  零位元組（硬停滯）仍允許標準砍半。
- 降速後 `restartBitRate` 與 `provenCeiling` 一併下修到新目標。
- 修正地板可能反而「拉高」低於地板之目標的邊界情況（`min(current, ...)`）。

**備註**：max 的 VBR burst 已由 `dataRateLimits`（1.5× soft）與 `vbvMaxBitRate`
（1.2× hard，iOS 26+）約束，故不再需要用「永久壓低天花板」來防 spike。

**測試**：新增 `StreamBitRateStrategyTests`（7 案例）：降速受 25% 上界約束、壅塞絕不調高、
持續壅塞逐格到地板且不低於地板、回升一次一格、回升能回到 max（回歸永久釘死 bug）、
`.reset` 回降速後安全值、零位元組砍半。

---

## 2026.09.11 05:01 音訊管線診斷 API + 混音對齊/聲道修正

**檔案**：`HaishinKit/Sources/Mixer/AudioPipelineDiagnostics.swift`（新增）、
`AudioRingBuffer.swift`、`AudioMixerTrack.swift`、`AudioMixerByMultiTrack.swift`、
`AudioMixerSettings.swift`、`AudioCaptureUnit.swift`、`AudioMixer.swift`、`MediaMixer.swift`、
`Docs/AUDIO_PIPELINE_DIAGNOSTICS.md`（新增）、`Docs/AUDIO_MULTITRACK_ALIGNMENT.md`、
`Docs/README.md`

**新增**：公開 `AudioPipelineDiagnostics` 與 `MediaMixer.audioPipelineDiagnostics()`，
讓 host（ReplyKit AHealth）能取樣混音管線的內部計數：`alignFireCount`、
`lastAlignDiff`、`alignDropped/InsertedSamples`、`skipInsertedSamples`、
`overflowDroppedSamples`、`resampleNoDataCount`、`outputFrames`、`mixerOutputFrames`。
這些是唯一能看到「幀數正常、但 1024-sample 封包內樣本被丟」的訊號。

**修正**：

- `AudioRingBuffer.align()` 加死區 `alignDeadband`（256 samples）：門檻內視為量測
  抖動不修正，避免來源抖動造成每幀微丟/微補（細碎斷音）。
- `AudioRingBuffer.append()` 的 PTS gap 改用 `appendZeros()` 把 0 樣本寫進尾端
  （正確位置），不再用 `skip` 搬到佇列最前面、把已緩衝樣本整體往後推。
- `AudioMixerSettings.outputFormatTrack`：輸出格式與 `mainTrack`（混音時鐘）脫鉤；
  `mainTrack = mic` 不再強制 mono 輸出。
- `AudioMixerTrack.audioConverter`：輸入聲道 > 輸出聲道時不設 `channelMap`，讓
  `downmix` 依 channel layout 做 L+R 平均，不再只取左聲道丟掉右聲道。
- `AudioMixerByMultiTrack.diagnosticsSnapshot()` 改用 queue 上維護、鎖保護的快取，
  不再 `queue.sync` 阻塞 `MediaMixer` actor。

**備註**：曾誤判 `align()` 有「output vs input 取樣率單位不一致」，後確認 `align`
作用在 `buffers[track]`（以 `outputFormat` 建立），無單位問題，該改動已回退。

---

## 2026.09.09 08:21 RTMP audio wire timestamp 改為 drift-aware preferred delta

**檔案**：`RTMPHaishinKit/Sources/RTMP/RTMPTimestamp.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`、
`RTMPHaishinKit/Tests/RTMP/RTMPTimestampTests.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPAuthenticator.swift`、
`RTMPHaishinKit/Sources/Util/MD5.swift`、
`RTMPHaishinKit/Tests/RTMP/RTMPAuthenticatorTests.swift`、
`HaishinKit/Sources/Mixer/AudioMixerByMultiTrack.swift`、
`HaishinKit/Sources/Mixer/AudioEchoRouteObserving.swift`、
`HaishinKit/Sources/Mixer/PlatformAudioEchoRouteObserver_iOS.swift`、
`HaishinKit/Sources/Mixer/PlatformAudioEchoRouteObserver_Default.swift`、
`HaishinKit/Tests/Mixer/AudioMixerByMultiTrackTests.swift`、
`HaishinKit/Tests/Mixer/MediaMixerTests.swift`、
`HaishinKit/Tests/Stream/StreamRecorderTests.swift`、
`Docs/PLATFORM_BOUNDARIES.md`、
`Docs/README.md`、
`.github/scripts/summarize-swift-testing-failures.sh`、
`.github/workflows/swift-tests.yml`

**診斷**：compressed audio wire timestamp 先前為了隔離 AAC source/callback cadence
抖動，使用 `packetDuration` 作為 `preferredDelta` 持續累加。這能避免 `20/37ms`
抖動上 wire，但也代表第一包 anchor 之後沒有持續參考原始 PTS；若來源 PTS 的
gap / drift 是真實同步資訊，可能被抹平，造成 A/V offset 被錯估或累積偏移。

**修正**：

- `preferredDelta` 仍作為主要 cadence，保留 AAC / Opus 穩定封包 duration。
- 每包比較 raw source PTS 與目前 wire playhead 的 drift；小於 80ms 視為 jitter
  忽略，超過門檻時每包最多以 5ms 受控校正，避免 audio wire timeline 與來源
  時鐘長期分裂。
- audio 落後 video 的 resync 判斷改用 audio/video wire playhead 比較，不再拿
  raw `when.seconds` 跟已補償的 video timestamp 混算。
- `RTMPTimestampTests` 移除已不會 throws 的 `timestamp.update` 呼叫前多餘 `try`，
  避免 Swift Testing macro 在 CI 產生大量 warning。
- 新增 GitHub Actions workflow，執行完整 RTMPHaishinKit iOS test suite，並用有顏色的
  info/error log、集中式 Actions annotation、summary 與 artifact 保存結果。
- workflow runner 使用 `macos-26`，並改用 iOS Simulator 的 `xcodebuild test`
  搭配 package scheme `HaishinKit-Package` 與 `-only-testing:RTMPHaishinKitTests`
  執行 RTMPHaishinKit tests，避免 `swift test` 跑成 macOS host tests 而誤撞
  iOS-only API。
- artifact upload 使用 `actions/upload-artifact@v6`，避免 Node.js 20 deprecation
  warning。
- VBV key 改用 raw string 保存，保留使用端的 `#available(iOS 26.0, ...)`
  runtime guard，避免舊 SDK 因未暴露 C symbol 而在編譯期失敗。
- `AudioMixerByMultiTrack` 的 AEC route observation 加上 iOS/tvOS/Catalyst 平台
  guard；macOS 沒有 `AVAudioSession` route API，改為保守啟用 AEC 且不監聽路由。
- 補上 `any NSObjectProtocol` / `any Decoder` / `any Encoder` / `any Error`，
  清理 Swift 6 existential warning。
- 清理 `RTMPConnection` 的 unused URL binding、未使用回傳值與 unnecessary `try?`
  warnings，降低 CI log 噪音。
- 清理 `RTMPStream` 的 `any Swift.Error` existential warning、多餘 `await` 與
  `publish` 回傳值未使用 warning。
- 移除 `RTCHaishinKit` 中已不存在的 `HaishinKitLogger.level` 舊 API 呼叫，避免
  package scheme 編譯 RTCHaishinKit target 時失敗。
- 補齊 `RTCHaishinKit` 的 `AudioCodecSettings.Format` mapping；HE-AAC / HE-AAC v2
  在 RTC codec mapping 回傳 nil，避免 enum 新 case 造成 switch non-exhaustive。
- 移除 iOS 16+ 才可用的 `URL.path()` 呼叫，改用 iOS 15 可用的 `.path` property，
  避免 package scheme 以 iOS 15 deployment target 編譯失敗。
- 更新 `RTMPChunkBufferTests` 以符合 `putMessage` 現行回傳完整 `Data` 的 API，
  不再使用舊 iterator `.next()` 測試寫法。
- 修正 RTMP/FME auth 使用的 MD5 實作：padding、block word 解析與 digest 輸出
  皆改為 MD5/RFC 1321 要求的 little-endian，恢復標準測試向量。
- 新增 deterministic RTMP auth command 測試，覆蓋 San Jose/FME `salt`、
  `opaque` / server `challenge` response，以及 Adobe auth command 生成。
- `RTMPChunkBufferTests.writeChunkSize` 改驗 RTMP chunk header、message length 與
  128-byte chunk boundary，避免用超長硬編碼 byte array 造成難讀且易誤判的失敗。
- `RTMPConnectionTests` 將連線失敗釋放測試改名為 `releaseWhenConnectFails`，
  並明確記錄 localhost RTMP endpoint 在 unit tests 中應不可用，避免把預期的
  `Connection refused` log 誤讀成 CI 異常。
- workflow 納入 `HaishinKitTests` iOS Simulator 與 macOS jobs，讓核心 media mixer、
  codec、ISO、screen 與 utility 測試和 RTMP transport tests 分開執行與彙總。
- `AudioDeviceUnitTests` 在沒有 simulator audio capture device 時跳過建立 device，
  避免核心測試因 CI 環境缺少硬體裝置而誤判。
- `AudioRingBuffer` 改用明確的 `storedSamples` 追蹤可讀資料量，避免 buffer 剛好寫滿
  capacity 時 `head == tail` 被誤判為空；overrun 時保留容量內最新 samples。
- `VideoCodecSettings` 在 `maxKeyFrameIntervalDuration <= 0` 時統一使用 2 秒 fallback，
  並讓 measured frame-rate 推導出的 frame-count option 使用同一個有效 duration。
- `Docs/CODEC_CONFIGURATION.md` 補充 keyframe interval 語意：目前 `0` 不代表交給
  VideoToolbox 自行決定；未來若需要 automatic，應以明確 strategy API 規劃。
- `AudioMixerByMultiTrackTests.keep44100` 改驗「至少產出一包且輸出 sample rate 保持
  44100」，避免把非同步 mixer 在 CI 上產出的批次數誤判成核心行為失敗。
- 新增多平台邊界設計規範，建議以 protocol/facade 集中 iOS、macOS、visionOS
  等平台專屬 API，避免核心 media pipeline 散落 platform condition。
- `AudioMixerByMultiTrack` 的 AEC route detection 改走 `AudioEchoRouteObserving`
  facade；iOS-family 實作處理 `AVAudioSession` route notification，其他平台使用
  保守預設，讓 mixer 主流程不再直接包含 route API 的 platform condition。
- 修正主包測試的 CI 假設：`AudioMixerByMultiTrackTests` 等待 serial queue 完成
  後再驗 `outputFormat` / `inputFormats`，`MediaMixerTests` 在沒有 camera device 時
  跳過 device attach，`StreamRecorderTests` 改用明確 fixture 與 throws expectation
  驗證檔案已存在情境，避免 fatal error。
- workflow 新增獨立 failure extraction step，集中擷取 Swift Testing 的 failed tests、
  failed suites、recorded issues 與 compiler diagnostics，並輸出 GitHub error
  annotations，避免在大量 passed log 中人工尋找失敗項。
- workflow 另加 macOS compile smoke job，避免 iOS test workflow 掩蓋 macOS target
  編譯退化。

**效果**：compressed audio timestamp 不回退到 source-time cadence，同時能低頻跟隨
真實來源 PTS drift；A/V resync 減少因時間軸混用造成的誤觸發。

---

## 2026.09.07 22:21 AAC compressed audio timestamp 不再信任 packet description cadence

**檔案**：`RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`、
`Docs/CHANGELOG_RTMP_SOCKET.md`

**診斷**：拉取 `http://localhost:882/live/livestream.flv` 約 8 秒片段後解析 FLV tag：

- audio payload 為 legacy AAC（sequence header `af001210`、raw packet `af01`），
  不是 E-RTMP audio exheader。
- audio tag timestamp 單調，沒有倒退、沒有 0 delta、沒有 >200ms 大跳。
- 但 audio delta 分佈為 `20ms x226`、`37ms x105`、`36ms x52`，平均約
  `26.8ms`，明顯不是 AAC LC 44.1k 每包 1024 samples 應有的約 `23.22ms`
  cadence。

**根因推定**：`AVAudioCompressedBuffer.packetDuration` 優先信任
`packetDescriptions[index].mVariableFramesInPacket`。對 AAC 這類固定幀長 codec，
部分 encoder / AudioConverter 輸出的 packet description 可能反映輸入 callback 區塊
節奏，而不是 AAC access unit 固定 duration，導致 source/callback cadence 再次污染
RTMP/FLV wire timestamp。

**修正**：

- AAC / HE-AAC / HE-AAC v2 / Opus 先使用 ASBD `mFramesPerPacket`，缺失時退回
  codec 標稱值（AAC 1024、Opus 960）。
- 只有未知 codec 才優先使用 packet description 的 `mVariableFramesInPacket`。

**效果**：compressed audio timestamp 應回到 codec media duration 推進，避免合法 AAC
payload 被 `20/36/37ms` wire cadence 排程成斷續音訊或累積 A/V 偏差。

---

## 2026.09.07 21:33 Audio session 恢復改為狀態感知 + 串接 restartAudioEncoding

**檔案**：`HaishinKit/Sources/Mixer/MediaMixer.swift`、
`Docs/MEDIA_MIXER.md`、`Docs/RTMP_RECOVERY_LIFECYCLE.md`

**診斷**：

- `MediaMixer` 監聽 `AVAudioSession.routeChangeNotification` 時，對有效 route
  reason 直接執行 `audioIO.reset()`。這只恢復 capture/mixer 輸入側，沒有保證
  RTMP outgoing audio codec output stream 與 publish consumer 被重接。
- route change 可能發生在 interruption 期間；此時 audio session 尚未穩定，立即
  reset capture 可能打亂 interruption ended 後依 `.shouldResume` 恢復的時序。
- 原 log 只記錄 route reason raw value，不足以確認事件發生時的 category、mode、
  current/previous route 與 `.shouldResume` 狀態。

**修正**：

- `MediaMixer` 新增 `isAudioSessionInterrupted` 與
  `needsAudioResetAfterInterruption`，interruption 期間收到
  `.oldDeviceUnavailable`、`.newDeviceAvailable`、`.routeConfigurationChange`
  時先延後 reset，等 interruption ended 且 `.shouldResume` 時再處理。
- 非 interruption 中的有效 route change 仍會 `audioIO.reset()`，但完成輸入側恢復
  後會對已掛上的 `StreamConvertible` output 呼叫
  `restartAudioEncoding(reason:)`。
- interruption ended 且 `.shouldResume` 時同樣會在 `audioIO.resume()` /
  `audioIO.reset()` 後呼叫 `restartAudioEncoding(reason:)`，讓既有 RTMP audio
  recovery API 負責重接 codec output stream 與 publish tasks。
- `MediaMixerOutput` 新增預設 no-op 的
  `mixer(_:didReceiveAudioSessionEvent:)` callback，讓 `MediaMixer` 能把 audio
  session event 丟給輸出端上報。
- `RTMPStream` 實作 audio session event callback，透過
  `connection?.log(.info, "Audio session event", detail: ...)` 送進
  `RTMPConnection.onLog`。
- audio session 狀態也會放入 `restartAudioEncoding(reason:)` 的 reason。event /
  reason 內含 `interrupted`、`reason`、`shouldResume`、`category`、`mode`、
  `currentRoute`、`previousRoute`。
- 更新 MediaMixer 與 RTMP recovery lifecycle 文檔，明確區分
  `audioIO.reset()`（capture/mixer 輸入側）與 `restartAudioEncoding(reason:)`
  （stream/output 編碼與發布管線）。

**效果**：音訊會話中斷、耳機/藍牙插拔、route configuration change 後，恢復流程會
根據當時 session 狀態決定是否立即 reset 或延後處理，並在輸入側恢復後串接既有
audio encoding recovery API，降低「capture 看似恢復但 RTMP 音訊仍無法正常輸出」
的機率。

---

## 2026.09.04 01:21 新增明確的編碼恢復 API（供 ReplayKit pause/resume 使用）

**檔案**：`HaishinKit/Sources/Stream/StreamConvertible.swift`、
`HaishinKit/Sources/Codec/AudioCodecSettings.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

**診斷**：

- 上層在 `broadcastResumed()` 後用「讀取目前 `videoSettings` 再原樣
  `setVideoSettings(settings)`」嘗試重建 encoder，但底層只有在 settings diff
  需要 invalidate session 時才會重建；相同 settings 不會重建 VT session。
- RTMP 的 video codec 重啟會換掉 codec output `AsyncStream`。若只重啟 codec、
  沒有同步重接 publish consumer，可能形成「encoder 已重啟但沒人收輸出」。

**修正**：

- `StreamConvertible` 新增 `restartVideoEncoding(reason:)` 與
  `restartAudioEncoding(reason:)`，讓上層以明確語意做 pause/resume recovery，
  不再依賴 settings setter 的副作用。
- `StreamConvertible` extension 提供 no-op fallback，避免外部自訂 stream conformer
  因新增 API 立即破壞編譯。
- `_Stream` 預設實作會重啟對應 codec。
- `RTMPStream` 覆寫為完整重啟 publish pipeline：停止 publish tasks、重啟
  outgoing codecs、重新建立 publish tasks，確保 consumer 接到新的 codec stream。
- RTMP public recovery 入口加入 3 秒 cooldown。高頻 app lifecycle/socket 事件會被
  節流並記錄 `restartVideoEncoding throttled` / `restartAudioEncoding throttled`；
  內部 stall detector 仍可依實際健康狀態呼叫 private pipeline restart，不被外部
  cooldown 誤擋。
- `AudioCodecSettings` 新增 RTMP/FLV 相容性優先的
  `recommendedRtmpFormat = .aac` 與 `recommendedRtmpBitrate = 128_000`。保留
  `bestAacFormat` / `bestAacBitrate` 作為低碼率效率優先策略，避免上層混淆。

**效果**：ReplyKit 等 ReplayKit 上層可在 broadcast resume 或來源停滯恢復時呼叫
`await rtmpStream.restartVideoEncoding(reason: "...")`，真正重建 video 發送管線。
完整設計說明見 `Docs/RTMP_RECOVERY_LIFECYCLE.md`。

---

## 2026.09.01 20:57 降低 onLog hot path 成本並補上 RTMP queue 保護上限

**檔案**：`HaishinKit/Sources/Util/Constants.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift`、
`RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

**診斷**：

- `RTMPSocket` 的 trace/debug log 先建立 `Task` 進 `RTMPConnection` actor 後才
  檢查 `minimumLogLevel`；即使預設 `.info` 會丟掉 trace/debug，hot path 仍已
  付出 Task allocation / actor hop 成本。
- `HaishinKit.logger.onLog` 是全域單槽。多個 `RTMPConnection` 會互相覆蓋；
  任一 connection close 時也可能把別人的 forwarding 清掉。
- RTMPStream → RTMPConnection 的 output `AsyncStream` 使用預設 unbounded，
  socket/backpressure 失效或 actor 暫時追不上時，encoded RTMP message 仍可能堆積。

**修正**：

- socket log forwarding 在建立 Task 前先用 captured `minimumLogLevel` 過濾，
  被丟棄的 trace/debug 不再產生 Task。
- `HaishinKitLogger` 新增 token-based `installLogHandler` /
  `removeLogHandler(id:)`，RTMPConnection 改用額外 handler，不再覆蓋全域
  `logger.onLog`。
- `HaishinKit` module logger forwarding 同樣在 Task 建立前做 level filter。
- RTMPStream audio bridge 改為 `.bufferingNewest(16)`，壅塞時優先保最新 audio
  buffer、降低延遲累積。
- RTMPStream output queue 與 RTMPConnection output queue 補上
  `.bufferingOldest(256)` emergency cap；正常節流仍靠 socket backpressure 在 raw
  frame 入口處丟棄，避免 encoded GOP 中途任意丟包。

**效果**：高 fps / 遊戲推流 / trace 診斷場景下，log 管線不再為預設會被過濾的
事件製造大量 Task；多 connection logging 不再互相踩線；RTMP output queue 有最後
保護線，避免異常壅塞時無界成長。

---

## 2026.09.01 09:35 修正 RTMP onMetaData 發送時序（避免 HTTP-FLV 顯示 `1/1000` fps）

**檔案**：`RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

**診斷**：拉取 live HTTP-FLV（`/live/livestream.flv`）解析 tag 後確認：

- video tag timestamp delta 正常，主要為 `16/17/20ms`，實際約 50~60fps
- FLV 內沒有 `onMetaData` / `framerate` script tag

因此 `1/1000` 並不是實際幀率異常，而是 downstream demuxer/player 在缺少
`framerate` metadata 時，退回顯示 FLV timestamp timebase（毫秒，`1/1000`）
造成的誤導性現象。

**根因**：`publish()` 在送出 RTMP `publish` command 前，先呼叫
`send("@setDataFrame", "onMetaData", metadata)`。多數 server 只會在
`NetStream.Publish.Start` 後接受/轉發 stream data，導致這筆 metadata 可能被
server 丟棄；同時 metadata 建構太早，video format 尚未成熟時可能缺少
width/height/framerate。

**修正**：

- `onMetaData` 改為等 `publishStart` 回應後才送，避免 publish 前資料被 server 吃掉
- 第一筆 metadata timestamp 固定為 `0`
- 若 publish 成功時 video metadata 尚不完整，第一個 encoded video frame 到達時，
  在 video sequence header 前補送一次含 video 欄位的 `onMetaData`
- `framerate` 優先使用 `expectedFrameRate`；若未設定但有 `frameInterval`，以
  `1 / frameInterval` 補上
- reset/reconnect 時清除 metadata 發送狀態，確保重推會重新送 metadata

**影響**：HTTP-FLV、SRS/Oryx 診斷頁、ffmpeg/播放器等依賴 `onMetaData`
推斷串流資訊的下游，不再因 metadata 缺失把 timebase `1/1000` 誤顯為 fps；
也降低平台端誤判解析資訊不完整的機率。

---

## 2026.08.27 23:59 Error propagation: `connectionLost(Error?)` 保留底層錯誤原文

**檔案**：`RTMPStream.swift`、`RTMPSocket.swift`、`RTMPConnection.swift`

**診斷**：當 socket recv 遇到底層錯誤（如 ENOSR POSIX 96）導致連線中斷時，error
在 RTMPSocket.didReceive 被 log 徎就丟失。上層 `deleteStream()` 只拋出
`.invalidState`，用戶看到「publish: failed with invalidState」但看不到真正原因。

**修正**：

- `RTMPStream.Error` 新增 `.connectionLost(Swift.Error?)`，攜帶底層錯誤
- `RTMPSocket` 新增 `lastRecvError` 屬性，記錄最后一次 recv error
- `RTMPStream.deleteStream(underlyingError:)` 接受底層錯誤，拋出 `.connectionLost(error)`
  而非 `.invalidState`
- `RTMPConnection.close()` 將 `socket.lastRecvError` 傳給 `deleteStream()`
- `performConnect` 的 catch block 新增 log 記錄 recv loop 結束的真正錯誤

**效果**：用戶現在看到 `publish: failed with connectionLost(Posix error 96: ...)`
而非 `invalidState`，可直接定位底層網路問題。

---

## 2026.08.27 23:23 `deleteStream()` 清理 pending continuation（修復重連後 `invalidState`）

**檔案**：`RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

**診斷**：當 socket recv 結束自動觸發 `close()` → reconnect 時，`deleteStream()` 被
呼叫但**不清理 `self.continuation`**。導致：

1. 第一次 publish 的 `withCheckedThrowingContinuation` 永遠掛著（task 洩漏）
2. 重連後第二次 publish 呼叫時，`self.continuation?.resume(throwing: Error.invalidState)`
   試圖清理舊 continuation → 產生 `invalidState` 錯誤
3. 若 `readyState` 未被重置，`resumePublishing()` 的 guard 會跳過 → republish 不發生

**徵兆**：RTMP log 顯示 `publish: failed with invalidState` + 重連循環

**修正**：`deleteStream()` 在 `stopPublishTasks()` 後增加 `continuation?.resume(throwing:)`

- `continuation = nil`，確保 pending 的 `withCheckedThrowingContinuation` 正常結束。

**效果**：重連流程中 `resumePublishing()` → `publish()` 可正常建立新的 continuation，
不再因舊 continuation 殘留而 `invalidState`。

---

## 2026.08.24 19:27 `packetDuration` nil 防禦 fallback（wire 永不退回 source-time）

**檔案**：`RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

**診斷**：確認 app 跑最新 build（829b510）後，audio wire 仍時而出現 20/37
（source-time 特徵，mean ~26.8ms）——代表 `packetDuration` 在 runtime 回傳 nil
（`AVAudioCompressedBuffer.format.sampleRate <= 0` 的異常格式），wire 退回
source-time cadence → 斷續音。

**修正**：compressed audio append 改用非 nil 的 fallback 鏈：
`packetDuration` → 上次有效值 → 標稱 AAC `1024/rate`（rate 未知用 48000）。
**wire 永不退回 source-time**。nil 時印一次 warn（`using fallback AAC duration`）
供診斷。

**效果**：就算 runtime 格式異常，wire 也依封包 duration 前進（23/24ms @44100），
斷續音來源消失。

## 2026.08.24 18:35 A/V offset 自動測量補償（video wire 對齊 audio）

**檔案**：`RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

**診斷**：ReplayKit 混音流的 `avOffset`（videoPTS - audioPTS）恆定 **-0.28s**
（video wire 落後 audio），長時間穩定不漂移。這是固定 lip-sync 偏差——來源
（screen capture PTS 比 mic/app audio 落後固定量）或 video 管線延遲造成。玩家
端偵測到 280ms 偏差會觸發 A/V 自動修正（棄音/插 silence）→ 聽到的「斷序/短暫
沒聲音」。

**修正**：

- 啟動後前 3 個 `.status`（~3s）量測 `avOffset`，取中位數，設
  `avOffsetCompensation = -median`
- video append 時對幀 PTS 加補償（`CMTimeAdd`），讓 video wire 一次向前跳動
  對齊 audio（<2000ms clamp 內）。audio 為同步基準（人聲為準），補 video
- `.reset`（重推）時重置量測，重新測量（每次連線 offset 可能不同）

**效果**：`[RTMP] info A/V offset compensated` log 顯示量測值與補償值；補償後
video wire 與 audio wire 對齊，玩家不再觸發 A/V 修正 → 斷序/短暫無聲消失。
代價：補償生效時 video wire 一次跳 ~0.28s（啟動期一次性跳動）。

## 2026.08.24 18:06 管線重啟防重入保險（避免誤判連發/重複建管線）

**檔案**：`RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

**動機**：stall 偵測若誤判連發，`restartVideoPipeline`/`restartAudioPipeline` 可能
重入或連續觸發。兩者共用同一個 `outgoing`（`stopRunning`/`startRunning` 重啟
video+audio 兩個 codec），若重入可能重複建 publish tasks、或丟幀窗口疊加
（restart 期間 video input / audio bridge 的 continuation 為 nil → 幀被丟）。

**修正**：`isRestartingPipelines` 旗標——兩個 restart 入口共用，已有一個在跑時
跳過並重置 stall 計數器（`defer` 確保結束後清除）。

**效果**：就算誤判，也只重啟一次，不會疊加。

## 2026.08.24 17:07 `publish throughput` log 節流為每 10 秒一筆

**檔案**：`RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

**動機**：`NetworkMonitor` 每 1s 發 `.status`，RTMPStream 每 1s 印一筆
`publish throughput`（含 avOffset/速率）。在熱受限裝置上，每秒 log（尤其經 #39
轉送到伺服器）增加發熱/CPU 與伺服器流量。

**修正**：`.status` 處理內節流——每 10 個 status（≈10s）才印一筆。計數器在
每次 status 結尾重置，印的是最後 1 秒快照，仍足以監測 avOffset 是否漂移。
stall 偵測/bitrate 策略仍維持 1Hz（不受影響，只 throttle log 輸出）。

## 2026.08.23 17:02 logger 多 handler 並存 + 輸出轉送到 connection.onLog（不需 Xcode 看內部日誌）

**檔案**：`HaishinKit/Sources/Util/Constants.swift`、`RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift`、`RTMPLogEvent.swift`

**動機**：framework 內部日誌（AudioMixerTrack 來源格式、AEC、resync、stall 等）
走 `logger`（HaishinKit module，os_log 之外），app 要看不方便（需 Xcode）。
RTMPConnection 已有一套 `onLog` 管線（app 可 `setOnLog` 送伺服器），但 logger
與它互不相通。此外 `logger.onLog` 原本只有**單一插槽**，connection 轉送與 app
自設 handler 會互相覆蓋。

**修正**：

- `logger` 改為 `public`（`nonisolated(unsafe) public var`）
- `HaishinKitLogger` 新增**多 handler 並存**：`addLogHandler` / `removeLogHandler`
  （thread-safe 列表），與主 `onLog` 插槽並存、互不覆蓋
- `RTMPConnection` 在 `init`（最早，catch 啟動期日誌）與 `performConnect` 註冊
  `logger.onLog` → 轉送 `connection.log()`（經 `await` hop 到 actor）；
  `close()`/`deinit` 解除
- 新增 `LogLevel → RTMPLogLevel` 對應

**使用方式**：

- **主要**：`connection.setOnLog`（單一插槽，未改變）——connect 後 framework
  內部所有 `logger.*` 輸出都會被轉送進來：

  ```swift
  await connection.setOnLog { event in
      // 送你的伺服器（sendlog）
  }
  ```

- **額外（有需要才用）**：`logger.addLogHandler`——不依賴 connection 時序，
  直接收 HaishinKit logger 日誌（例如 mixer 比 connection 早啟動時要收啟動期
  的 track 格式日誌），與 connection 轉送並存：

  ```swift
  HaishinKit.logger.addLogHandler { level, message in
      // 送你的伺服器
  }
  ```

`minimumLogLevel`（預設過濾 trace/debug）照常生效。connect 後會先印一條
`HaishinKit.logger forwarding to onLog is active` 確認轉送入口。

## 2026.08.23 01:23 路由感知自動 AEC：耳機無回音時自動停用

**檔案**: `HaishinKit/Sources/Mixer/AudioMixerByMultiTrack.swift`

**動機**：AEC（NLMS）約 94–188M ops/s，且在熱受限裝置上可能推高整體發熱而間接
影響 video fps（量測 AEC on/off 約差 ~10fps，但受畫面內容/散熱混淆）。而物理回音
**只在 App 聲音從喇叭/外部輸出外放時才存在**——主播戴耳機監聽（常見）時根本沒有
回音可消，AEC 純粹浪費 CPU 且徒增 artifacts 風險。

**修正**：

- `AudioMixerByMultiTrack` 監聽 `AVAudioSession.routeChangeNotification`
- `routeHasEchoPath()`：耳機（`.headphones`/`.headsetMic`）、聽筒（`.builtInReceiver`）、
  藍牙耳機（`.bluetoothHFP`/`.bluetoothA2DP`）→ 無回音 → **自動停用 AEC**
  （mic 直通、零計算）；喇叭/外部輸出 → 才啟用 AEC
- 路由切回喇叭時重設濾波器（聲學路徑已變，重新收斂 + 淡入）
- 路由資訊缺失時保守預設啟用（保留 AEC）

**效果**：戴耳機推流 → 0 AEC 成本 + 0 artifacts；喇叭外放 → 才負擔 AEC 成本。
串流中途拔插耳機即時反應，無需重啟。

## 2026.08.23 01:23 修正 AEC 過度自適應造成的電磁音（爆音/斷層）

**檔案**: `HaishinKit/Sources/Mixer/AudioEchoCanceler.swift`

**診斷**：NLMS AEC 開啟時，真實音樂/人聲（高度相關、週期性內容）會讓
`updateStep = 0.2` 的濾波器**獵振（overshoot/oscillate）**，殘差出現樣本斷層
（解碼後測得 30s 內 39 個 jump > 8× 局部斜率的爆音，呈 burst 分佈）；關閉 AEC
即消失，確認是 AEC 所致。合成測試（正弦+雜訊 reference）無法複現，因真實內容
的相關性更高。

**修正**：

- `updateStep` 0.2 → 0.05（保守步長，大幅降低獵振）
- 新增 `maxTapStep = 0.02`：單次單 tap 更新幅度上限——即便雙講偵測漏判、
  濾波器誤追人聲，也壓住單次跳動，不會造成可聽爆音
- 新增收斂淡入（`fadeFrames = 23`，~0.5s）：前 0.5s 相消強度從 0 漸增，
  避免濾波器**半收斂期的錯位相消**殘差（電磁音的另一個來源）

**效果**：合成驗證仍達 17.9dB 回音衰減、人聲保留、無新增不連續。收斂速度略降
（前 ~1s 回音衰減較少，之後穩定）。

## 2026.08.22 22:28 修正 packetDuration nil 時 audio wire 退回 source-time cadence

**檔案**: `RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

**診斷**：

- 實際 stream（app 已跑 current HEAD）audio wire delta 出現 `20/20/37ms`（mean ~26ms），
  正確應為 AAC 48k 的 `21/21/22ms`。ffprobe 抓 live FLV 為 ground truth；
  mpegts.js 每 ~360ms 偵測到 audio-ahead gap、插 silence → 斷續音 + 累積 A/V 錯位
- `.cortexkit/verify-ts.swift` 複現：preferredDelta 路徑永不產生 20/37；source-time
  路徑（preferredDelta nil）產生 `20/20/37`、mean 25.86ms 與實測 26.08ms 吻合
- 根因：`AVAudioCompressedBuffer.packetDuration` 對無法判定的格式**回傳 nil** →
  `RTMPTimestamp.update` 的 `preferredDelta` 為 nil → wire 退回 source-time cadence

**修正**：

- `packetDuration` **永不回傳 nil**：packet description → ASBD mFramesPerPacket →
  codec 標稱幀長（AAC 1024 / Opus 960）三層 fallback，compressed audio 的 wire 永遠
  依封包 duration 前進、不再追隨來源時間節奏
- 呼叫端：`packetDuration` 異常（僅 sampleRate <= 0）時記錄一次 warn，可診斷

**效果**：

- audio wire 穩定為 21/21/22ms，斷續音與累積 A/V 錯位消除

---

## 2026.08.22 10:33 新增雙軌物理回音消除（簡易 NLMS AEC）

**檔案**:

- `HaishinKit/Sources/Mixer/AudioEchoCanceler.swift`（新增）,
- `HaishinKit/Sources/Mixer/AudioMixerByMultiTrack.swift`
- `HaishinKit/Sources/Mixer/AudioMixerSettings.swift`
- `Examples/iOS/Screencast/SampleHandler.swift`

**診斷**：

- 跨軌 PTS 對齊（第 33 條）解決處理層回音，但**喇叭外放被 mic 收音**的物理回音仍讓同一段聲音出現兩次
- AEC 兩大前提已滿足：reference 訊號可用（App 軌就是被收音的原聲）、兩軌時間已對齊

**修正**：

- 新增 `AudioEchoCanceler`：NLMS 自適應濾波器（1024 tap ≈ 21ms @48k）
- 以 App 軌為 reference、mic 為 target，`ŷ[n] = Σ w[k]·ref[n-k]`

  相減後輸出乾淨人聲；雙講偵測（`micPower > 2×refPower`）凍結更新防發散

- `AudioMixerByMultiTrack`：每 channel 一個 canceler，reference 逐幀餵入、mic 幀進混音 buffer 前先消除（serial queue 上，非執行緒安全）
- `AudioMixerSettings`：新增 `isEchoCancellationEnabled`（預設 false）與 `echoCancellationReferenceTrack`（必填，指向 app 音訊軌
- 預設 `UInt8.max` = 未設定 → AEC 停用）
- **AEC target（mic）自動取「非 reference 的軌」，與 mainTrack 完全脫鉤**
- 修正舊設計缺陷（mainTrack 若是 app 軌會把 app 誤當消除目標）
- 自訂 Codable 向後相容（decodeIfPresent）
- `SampleHandler`：廣播啟動時啟用（此 app 接線 app→track 1、mic→track 0，reference 顯式 = 1）
- `AudioMixerByMultiTrack`：**混音時鐘 fallback**——main track 靜默（落後或從未輸出）時，其他軌的輸出接手推進時間軸，mix 不再停滯
- （例如 main=app 而 app 沒有播放聲音時 mic 仍持續輸出）
- 正常情形仍由 main track 驅動（避免其他軌搶先觸發造成內容被 align 丟棄）

**效果**：

- 合成 echo path（延遲 50 samples、增益 0.5）實測：收斂後回音衰減約 18dB、雙講人聲保留、雙講後濾波器不發散（`.cortexkit/verify-aec.swift` 3 情境全過）
- 為**衰減**非完全消除；戴耳機則無此問題

詳細說明見 [Docs/AUDIO_MULTITRACK_ALIGNMENT.md](Docs/AUDIO_MULTITRACK_ALIGNMENT.md)

---

## 2026.08.22 09:22 修正 ReplayKit 多軌音訊跨軌對齊（回音 / 撕裂）

**檔案**:

- `HaishinKit/Sources/Mixer/AudioRingBuffer.swift`
- `HaishinKit/Sources/Mixer/AudioMixerByMultiTrack.swift`
- `Examples/iOS/Screencast/SampleHandler.swift`
- `HaishinKit/Tests/Mixer/AudioRingBufferTests.swift`

**診斷**：

- ReplayKit 廣播同時推流 `.appAudio`（track 1）與 `.audioMic`（track 0），下游出現回音、撕裂（梳狀濾波）與偶發斷音
- 來源端兩軌**共用同一來源時鐘**（host-time PTS），`when.sampleTime` 本質上落在同一條輸出樣本軸上——「時間戳應該一致」的前提正確
- 混音端是**先到先混**：`AudioRingBuffer` append 把來源 PTS 算完 gap 後就丟棄（純 FIFO）
- `AudioMixerByMultiTrack.render` 依抵達順序消耗各軌，兩軌的起始相位差與動態漂移以錯誤的相對位置混入 → 相關內容（mic 收到外放）即回音
- 另：`SampleHandler` 的 `isAppendingAudioMic/App` guard 在 actor 忙碌時靜默丟音訊幀，mic/app 非相關性掉幀在混音造成 silence 缺口（撕裂）

**修正**：

- `AudioRingBuffer` 新增 `align(to:)`：以 main track 的 sampleTime 為基準把消耗前端對齊到正確位置軸——前端早於混音位置 → 丟棄過期樣本（消除相位差回音）

  晚於 → 前方補 silence。對齊點 = `sampleTime - counts`（含 pending skip），持鎖運算，trace 日誌只在調整 ≥ 4096 samples 時記錄

- `AudioMixerByMultiTrack.render()`：非 main track render 前 `align(to: sampleTime)`；main track 是時鐘本身，不可對齊
- `SampleHandler`：移除 `isAppendingAudioMic/App` guard 與旗標（保留 `dataReadiness == .ready`）
  
  audio append 在 mixer 自己的 serial queue 上處理，排隊 append（保留 PTS）比丟幀正確；`isAppendingVideo` 保留

- 驗證：`.cortexkit/verify-align.swift`（純整數鏡像，7 情境全過）+ `AudioRingBufferTests` 新增 4 個 align 單元測試

**效果**：

- 兩軌混音以來源 PTS 對齊（來源 PTS 不再被丟棄），起始相位差與積壓不再混入錯誤位置
- 回音/撕裂消除；actor 忙碌時音訊改為排隊而非靜默丟幀，不再有非相關性 silence 缺口
- 混音時鐘維持連續式（main 停滯時兩軌保持鎖定）；處理層回音已解，物理回音（喇叭外放被 mic 收音）仍須 AEC/耳機

詳細說明見 [Docs/AUDIO_MULTITRACK_ALIGNMENT.md](Docs/AUDIO_MULTITRACK_ALIGNMENT.md)

---

## 2026.08.06 20:09 修正 AAC 音訊 RTMP timestamp cadence 抖動

**檔案**: `RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`, `RTMPHaishinKit/Sources/RTMP/RTMPTimestamp.swift`, `RTMPHaishinKit/Tests/RTMP/RTMPTimestampTests.swift`

**診斷**：

- SRS 推流診斷頁顯示 AAC payload 本身合規：sequence header 為 `AF 00 12 10`（AAC-LC / 44.1k / stereo），raw packet 為 `AF 01`
- 但 FLV audio tag timestamp 間距出現 `20ms` 與 `36/37ms` 交錯
- 44.1k AAC 每包 1024 samples 的 media duration 應約 `23.22ms`，因此異常集中在 RTMP/FLV timestamp cadence，而非 AAC frame bytes

**修正**：

- `RTMPTimestamp.update` 新增 `preferredDelta`，讓 compressed audio 可用「該包音訊實際代表的 media duration」推進 wire timestamp
- `RTMPStream` audio raw packet 發送改用 `AVAudioCompressedBuffer.packetDuration`
  - 優先讀 packet description 的 `mVariableFramesInPacket`
  - 無 packet description 時 fallback 到 ASBD `mFramesPerPacket`
  - AAC 類格式若 ASBD `mFramesPerPacket` 為 0，固定 fallback 到 `1024 / sampleRate`
- `preferredDelta` 路徑的 `updatedAt` / `cumulativeTime` 改為累加實際送出的整數 RTMP ms，避免內部時間軸與 wire timestamp 分裂
- 保留既有 A/V resync 安全網：小抖動用 packet duration 平滑；若 audio source time 真的落後超過約 500ms，仍允許一次大跳追到 video 附近
- 新增測試覆蓋 source time `20/37/20ms` 抖動時，44.1k AAC 仍輸出約 `23/23/23/23/24ms` 的 RTMP delta

**效果**：

- 不改 AAC payload、不改 sequence header
- FLV/RTMP audio timestamp 依壓縮音訊 media duration 單調平滑前進
- 診斷頁 audio 間距應由 `20/36/37ms` 改為接近 `23/23/23/23/24ms`，降低播放器將合法 AAC 誤排程成斷續音訊的機率

---

## 2026.06.19 03:18 VBR (Variable BitRate) 支援修正與 Bug 修復

**檔案**: `Sources/Codec/VTSessionOptionKey.swift` `Sources/Codec/VideoCodecSettings.swift`

### Availability 修正

- `kVTCompressionPropertyKey_VariableBitRate` 的 `@available` 從 **iOS 26.0** 下修至 **iOS 13.0**
- 同步修正 `VideoCodecSettings.BitRateMode.variable` 的 availability

> 原因：VBR constant 在 iOS 13 實際上就已存在並可運作，Apple 直到 iOS 26 才正式公開文檔。

### Bug 修復：`VariableBitRate` 屬性值型別錯誤

**問題**：`makeOptions()` 與 `apply()` 將 `bitRate`（整數）直接傳入 `kVTCompressionPropertyKey_VariableBitRate`。

但此屬性是 `CFBoolean` 開關（enable/disable），應傳入 `kCFBooleanTrue` 而非數值。

後果：

- `.variable` 模式下 `kVTCompressionPropertyKey_AverageBitRate` 從未被設定，encoder 沒有目標碼率
- 即使 VBV 參數正確，VBR 也無法正常運作

**修復**：

- `makeOptions()` 與 `apply()` 中，`.variable` 模式改以 `.averageBitRate` key 傳入 `bitRate` 數值（作為目標碼率）
- `.variable` 模式額外插入 `VariableBitRate = kCFBooleanTrue` 啟用 VBR

```swift
// ❌ 原本：VariableBitRate = NSNumber(bitRate) — 型別錯誤
.init(key: .variableBitRate, value: NSNumber(value: bitRate))

// ✅ 修正後：AverageBitRate = bitRate（目標碼率）+ VariableBitRate = true（啟用 VBR）
.init(key: .averageBitRate, value: NSNumber(value: bitRate))
// ... 並在 options 中加入：
options.insert(.init(key: .variableBitRate, value: kCFBooleanTrue))
```

**生效條件**：所有使用 `bitRateMode = .variable` 的情境。

### VBR 模式改進：自動套用資料率限制

**檔案**: `Sources/Codec/VideoCodecSettings.swift`

#### 改動

1. **`dataRateLimits` 延伸至 VBR 模式**（`makeOptions()` + `apply()`）
   - 原本 `.variable` 模式完全跳過 `dataRateLimits` 設定，encoder 無軟上限
   - 現在 `.variable` 與 `.average` 共用同一套 `dataRateLimits` 邏輯：
     - 自動值：`bitRate / 8 * 1.5` bytes/s，1 秒窗口（即 1.5× bitrate 軟上限）
     - 使用者可手動設定自訂值
   - 此保護在所有 iOS 版本上皆有效

2. **`vbvMaxBitRate` / `vbvBufferDuration` 自動計算**（`makeOptions()`）
   - VBR 模式下若使用者未指定，自動設 `vbvMaxBitRate = bitRate * 12/10`、`vbvBufferDuration = 1.0`
   - 集中於 iOS 26.0+ 的 `#available` 區塊內，與其他 VBV 參數一起管理

3. **`apply()` bitrate 變更路徑同步更新限制**
   - VBR bitrate 變更時重新計算 `dataRateLimits` 寫入 VT session
   - iOS 26.0+ 自動補上 `vbvMaxBitRate` / `vbvBufferDuration`（當使用者未自訂時）

#### 原因

VBR 模式下 encoder 為了畫質可瞬間暴衝遠超過 `bitRate`。若缺乏 `dataRateLimits`（軟上限），這些大 frame 會塞爆 RTMP output queue

觸發 `publishInsufficientBWOccured`，導致 bitrate 死亡螺旋。`dataRateLimits` 提供 1.5× 軟上限約束，在**所有 iOS 版本**上防止 encoder 暴衝。

#### 生效條件

- `bitRateMode == .variable`
- `dataRateLimits`：**所有 iOS 版本**
- `vbvMaxBitRate` / `vbvBufferDuration`：iOS 26.0+ / tvOS 26.0+ / macOS 26.0+

---

## 2026.06.19 03:18 新增 VBV (Video Buffering Verifier) 參數

**檔案**: `Sources/Codec/VTSessionOptionKey.swift` `Sources/Codec/VideoCodecSettings.swift`

新增以下 VideoToolbox 屬性支援：

| 屬性 | 對應 VT Key | iOS Availability |
| --- | --- | --- |
| `vbvMaxBitRate` | `kVTCompressionPropertyKey_VBVMaxBitRate` | iOS 26.0+ |
| `vbvBufferDuration` | `kVTCompressionPropertyKey_VBVBufferDuration` | iOS 26.0+ |
| `vbvInitialDelayPercentage` | `kVTCompressionPropertyKey_VBVInitialDelayPercentage` | iOS 26.0+ |
| `estimatedAverageBytesPerFrame` | `kVTCompressionPropertyKey_EstimatedAverageBytesPerFrame` | iOS 17.0+ |

這些屬性在 `makeOptions()` 和 `apply()` 中都會正確寫入 VTCompressionSession。

---

## 2026.06.19 03:18 新增 Quality Mode 位元率控制

**檔案**: `Sources/Codec/VideoCodecSettings.swift`

- `BitRateMode` 新增 `.quality` 模式（iOS 8.0+）
- `VideoCodecSettings` 新增 `quality: Float?` 屬性（範圍 0.0 ~ 1.0）
- `.quality` 模式下會設 `kVTCompressionPropertyKey_Quality` 而非 bitrate-based 控制

---

## 2026.06.19 03:18 Adaptive BitRate 策略重寫

**檔案**: `Sources/Stream/StreamBitRateStrategy.swift`

### 恢復速度加快

- `statusCountsThreshold` 從 **15** 降為 **5** → 只要 5 秒健康就開始回升
- 每次增量從 `mamimumVideoBitRate / 10` 改為 `/ 5` → 每次回升 **20%**

### Zero-Byte 時也降 Bitrate

原本 bug：`currentBytesOutPerSecond == 0` 時只降 framerate 不降 bitrate
修正後：每次 zero-byte 事件將 bitrate **砍半**

### 加入降速冷卻

- `insufficientBWCooldown = 3`：觸發 `publishInsufficientBWOccured` 後，至少要等 3 個 `.status` 事件才能再次降速
- 防止連續擁塞事件把 bitrate 反覆打到地板

### Reset 時一併歸零 frameInterval

原本 `reset` 只恢復 bitrate 沒恢復 frameInterval，修正後一併歸零。

### 移除 zeroBytesOutPerSecondCounts 與 frameInterval 干預

**問題**：`publishInsufficientBWOccured` 路徑中，`zeroBytesOutPerSecondCounts` 只增不減，用來逐步降低 frameInterval（30fps → 10fps → 5fps 鋸齒狀循環）

這會讓 encoder 的 frameInterval 突然跳變，導致輸出幀率不穩定、PTS 抖動，表現為畫面頓挫（PPT）。

**修正**：

- 移除 `zeroBytesOutPerSecondCounts` 屬性與所有引用
- 移除 `publishInsufficientBWOccured` 中對 `frameInterval` 的全部寫入
- 移除除法遞減 `Int(...) / (zeroBytesOutPerSecondCounts + 1)`，改為直接使用 raw throughput
- 策略現在只調整 `bitRate`，不干預 encoder 幀間隔

**效果**：

- 消除因 frameInterval 跳變造成的幀率抖動
- bitrate 計算不再受不準確的計數器干擾
- 單一關注點：ABR 只負責碼率，幀率控制回歸 encoder 自主決策

---

## 2026.06.19 03:18 NetworkMonitor 佇列擁塞檢測強化

**檔案**: `Sources/Network/NetworkMonitor.swift`

### 新增絕對佇列大小閾值

- `maxQueueBytesThreshold`（預設 **512 KB**）：當 `queueBytesOut` 超過此值且持續 **2 次**採樣，觸發 `publishInsufficientBWOccured`
- 解決原廠只檢查「佇列是否連續遞增」的盲點：若佇列卡在超高水位但不再成長，原本永遠不會觸發擁塞

### 方向檢測放寬

原本只有 `total == measureInterval - 1`（即 3 次全部遞增）才觸發
修正改為 `measureInterval - 1 <= total`（2 次以上遞增即觸發），對波動更敏感

---

## 2026.06.19 03:18 RTMPSocket 佇列統計安全

**檔案**: `Sources/Network/RTMPSocket.swift`（無修改，經審查確認安全）

`queueBytesOut` 有 `connected` flag 保護 + actor 隔離，`send()` 在 `.ready` 前不會被執行，統計正確。無需變更。

---

## 2026.06.19 03:46 移除 Logboard 外部依賴，改用 OSLog

**檔案**: `Package.swift` + 所有 `Constants.swift` + 移除 `import Logboard`

- 原因：Logboard (`shogo4405/Logboard`) 在 Windows 環境下 git checkout 會因檔案路徑包含 `:` 而失敗
- Logboard 內部使用全域 pthread_mutex 保護日誌寫入，高頻 logging 時有鎖競爭
- 每次 log 都會先 evaluate 參數字串拼接再決定是否輸出（無 lazy formatting）
- 改用 Apple 內建 `OSLog.Logger`，零鎖競爭、lazy formatting、支援 Instruments 過濾

---

## 2026.06.19 03:18 改動檔案總覽

| 檔案 | 修改類型 |
| --- | --- |
| `Sources/Codec/VTSessionOptionKey.swift` | VBR availability 修正 + 新增 VBV/EstimatedBytes keys |
| `Sources/Codec/VideoCodecSettings.swift` | VBR/Quality availability + 新屬性 + makeOptions/apply 擴充 |
| `Sources/Stream/StreamBitRateStrategy.swift` | ABR 演算法重寫 |
| `Sources/Network/NetworkMonitor.swift` | 佇列擁塞檢測加入絕對閾值 |
| `Package.swift` + 各 module Constants.swift | Logboard → OSLog 遷移 |
| `Sources/Codec/VTDecompressionSession+Extension.swift` | decode 失敗 log（throttled） |
| `Sources/Screen/DisplayLinkChoreographer.swift` | macOS frameInterval=0 時 fallback |
| `Sources/Stream/MediaLink.swift` | audio clock 僅在 advancing 時使用 |
| `Sources/RTMP/RTMPMessage.swift` | truncated RTMP User Control 防 crash |

---

## 2026.06.19 05:38 Port: 截斷 RTMP User Control 訊息防 Crash

**對應上游 PR**: [#1922](https://github.com/HaishinKit/HaishinKit.swift/pull/1922)

**檔案**: `Sources/RTMP/RTMPMessage.swift`

`RTMPUserControlMessage.init` 原本直接取 `header.payload[1]` 和 `payload[2..<count]` 不做長度檢查。

收到少於 6 bytes（2-byte event + 4-byte value）的 malformed 訊息時，Swift bounds check 直接 SIGTRAP，crash 整個 process。

### 修法

- `Data(header.payload)` 先轉成 0-based copy（Data slice 保留 parent 的 indexing offset）
- `guard 6 <= payload.count` 長度不足直接回 `.unknown` / `0`
- 正常訊息行為不變

---

## 2026.06.19 05:38 修復 RTMP Chunk `.two` Header 寫入範圍錯誤

**檔案**: `Sources/RTMP/RTMPChunk.swift:305`

```swift
// ❌ ClosedRange — 4 bytes 範圍但只寫入 3 bytes，第 4 byte 保留舊資料
data.replaceSubrange(position...position + 3, with: message.timestamp.bigEndian.data[1...3])
// ✅ Half-open range — 精準 3 bytes
data.replaceSubrange(position..<position + 3, with: message.timestamp.bigEndian.data[1...3])
```

`.zero` 與 `.one` chunk type 正確使用 `..<` half-open range，唯獨 `.two` 誤用 `...` ClosedRange。

第一個 `.two` chunk 送出後下一個 chunk 的 basic header 被污染，串流資料從該點開始損毀，造成部分 RTMP 伺服器斷流。

---

## 2026.06.19 21:26 E-RTMP 參數改為不預設送出

**檔案**: `Sources/RTMP/RTMPConnection.swift:261-263`

```swift
// ❌ 預設送出 fourCcList / videoFourCcInfoMap / audioFourCcInfoMap
fourCcList: [String]? = RTMPConnection.supportedFourCcList,
// ✅ 改為 nil，只有明確傳入時才送
fourCcList: [String]? = nil,
```

建制 `RTMPConnection()` 時 `fourCcList` / `videoFourCcInfoMap` / `audioFourCcInfoMap` 預設值自非 nil 改為 `nil`

connect command 中只有非 nil 時才加入。避免不支援 Enhanced RTMP 的伺服器因收到未知欄位而拒絕連線。

---

## 2026.06.19 22:00 底層設計問題修復

### `maxKeyFrameIntervalDuration` 無法動態更新

**檔案**: `Sources/Codec/VideoCodecSettings.swift`

`invalidateSession()` 原本把 `maxKeyFrameIntervalDuration` 列為需要重建 session 的條件之一，但 `apply()` 卻沒有對應的動態更新邏輯。

後果：

- 改 `maxKeyFrameIntervalDuration` 會觸發 `invalidateSession` → 砍掉整個 VTCompressionSession 重建
- 重建期間 encoder 無法處理 frame，造成短暫斷流
- 如果 encoder 沒收到 frame 就不會觸發 rebuild，改值永遠不生效

修法：

- 從 `invalidateSession()` 中移除 `maxKeyFrameIntervalDuration`
- 在 `apply()` 中加入 `VTSessionSetProperty` 直接對執行中的 session 下指令（VideoToolbox 支援 runtime 更改此屬性）

### `videoInputBufferCounts` 預設 unbounded + computed property 設計缺陷

**檔案**: `Sources/Stream/OutgoingStream.swift`

```swift
// ❌ computed property，每次 access 都 new 一個 AsyncStream
package var videoInputStream: AsyncStream<CMSampleBuffer> {
    if 0 < videoInputBufferCounts {
        return AsyncStream(..., bufferingPolicy: .bufferingNewest(videoInputBufferCounts)) { ... }
    } else {
        return AsyncStream { ... }  // unbounded!
    }
}
```

三個問題：

1. **預設值 `-1` 進入 unbounded 分支** — encoder 跟不上時 frame 無限累積在 AsyncStream buffer，記憶體暴漲、latency 無限增加
2. **computed property 每次 access 建立新 Stream**

    雖然 `videoInputContinuation.didSet` 會 `oldValue?.finish()`

    但如果 reconnect 時有 race condition，中間的 frame 全部遺失

3. **`setVideoInputBufferCounts` 只能在 publish 前生效** — publish 時 `for await` 只 access `videoInputStream`
4. 一次建立 AsyncStream，之後再改 count 不影響已存在的 stream

修法：

- 預設值改為 `5`，使用 `.bufferingNewest(5)`，避免 unbounded 累積
- `setVideoInputBufferCounts` 仍應在 publish 前呼叫

### `CMVideoFormatDescription.configurationBox` 無 fallback

**檔案**: `Sources/Extension/CMVideoFormatDescription+Extension.swift`（兩個 module 各有一個）

原本實作只從 `kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms` extension dictionary 撈 `avcC`/`hvcC`：

- 如果 format description 沒有此 extension → 回 nil
- 如果 format description 是 H.264/H.265 但不包含 atoms → 回 nil

後果：`RTMPVideoMessage(streamId:timestamp:formatDescription:)` 在 `didSet` 中因 `configurationBox` 為 nil 而回傳 nil，sequence header

**從未送出**。RTMP receiver 收不到 AVCDecoderConfigurationRecord，無法解碼任何視訊幀，表現為全黑畫面或串流 0x0。

修法：

- 原本的 extension atoms 查詢保留為優先路徑
- 撈不到時啟用 fallback：`CMVideoFormatDescriptionGetH264ParameterSetAtIndex` 直接取出 SPS/PPS NAL units
- 手動組合 `AVCDecoderConfigurationRecord`，透過其 `data` getter 產生正確的 avcC box
- HEVC 路徑暫回 nil（待補）

### `makeFormatDescription()` 陣列越界 crash

**檔案**:

- `Sources/Codec/AVCDecoderConfigurationRecord.swift:46`
- `Sources/Codec/HEVCDecoderConfigurationRecord.swift:35`

```swift
// ❌ pictureParameterSets / sequenceParameterSets 為空時直接 crash
return pictureParameterSets[0].withUnsafeBytes { ... }
```

當 `init(data:)` 收到空或格式錯誤的二進位資料時，`sequenceParameterSets`、`pictureParameterSets`、或 `array[.vps/sps/pps]` 保持空陣列。

`makeFormatDescription()` 直接 index `[0]` 導致 Swift bounds check SIGTRAP。

修法：在索引前 `guard !array.isEmpty`。

### 隱患觀察：Pipeline 跨多層 AsyncStream，每層獨立 buffer

完整視訊路徑 chain：

```swift
MediaMixer.append() → VideoCaptureUnit → VideoMixer
  → _output.yield()  (AsyncStream #1)
  → MediaMixer startRunning Task #2
  → RTMPStream.mixer(_:didOutput:) 
  → mixerVideoContinuation.yield() (AsyncStream #2)
  → RTMPStream consumer → append(sampleBuffer) 
  → outgoing.append(sampleBuffer)
  → videoInputContinuation.yield() (AsyncStream #3)
  → OutgoingStream consumer → append(video:)
  → VideoCodec.append() → VTCompressionSessionEncodeFrame
  → outputHandler yield() (AsyncStream #4)
  → outgoing.videoOutputStream consumer → append(video)
  → RTMPVideoMessage → doOutput()
```

**三層中間 AsyncStream**（`_output`、`mixerVideoContinuation`、`videoInputStream`）各自有獨立 buffering policy，encoder 端沒有背壓機制傳回 source。

當 encoder 跟不上時，frame 堆在 `videoInputStream` 的 buffer 裡而非在 source 端丟棄，導致延遲持續增加。

短期內 `videoInputBufferCounts` 限制 buffer 大小（`.bufferingNewest` 丟棄最舊幀）已可控制，長期應考慮合併 Stream 層數或導入 actor-based backpressure。

---

## 2026.06.19 23:22 支援語音通話（Voice Chat）與直播共存

> [!WARNING]
> 此功能可能已移除：`AudioRouteManager` 與 `MediaMixer.setVoiceChatEnabled()` 已於第 18 條移除，本條目僅保留歷史脈絡。

**新增檔案**: `Sources/Mixer/AudioRouteManager.swift`
**修改檔案**: `Sources/Mixer/MediaMixer.swift`

### 背景

當直播中需要同時進行語音通話（例如 LINE 通話或自建 VoIP）時，存在兩個衝突：

1. **AVAudioSession Category 衝突** — 串流 mic 需要 `.playAndRecord`，但預設會 duck 其他 app 音訊
2. **音源衝突** — ReplayKit 的 `.audioMic` 與 AVAudioEngine 的 mic tap 會產生雙重音訊

### 實作方式

#### `AudioRouteManager`（iOS 限定）

- **AVAudioSession** 設定為 `.playAndRecord` + `.voiceChat`
- mode + `.mixWithOthers` + `.allowBluetooth` + `.defaultToSpeaker` + `.allowAirPlay`
  - 保證 mic 可錄音
  - 不中斷背景音樂或其他 app 音訊
  - 通話聲音走揚聲器而非聽筒
- **AVAudioEngine** 啟動後在 `inputNode` 上安裝 tap
  - tap callback 定期提供 `AVAudioPCMBuffer`
  - 透過 `Task { await mixer.append(buffer, when:) }` 餵入現有 audio pipeline
  - 沿用原本的 `AudioCaptureUnit` → `AudioMixer` → `AudioCodec` → RTMP 路徑，不需改寫編碼邏輯

#### `MediaMixer.setVoiceChatEnabled(_:)`

```swift
// 啟用：語音通話 + 直播共存
try mixer.setVoiceChatEnabled(true)

// 停用：恢復純直播模式
mixer.setVoiceChatEnabled(false)
```

- 啟用時自動設定 AVAudioSession 並啟動 AVAudioEngine tap
- 停用時停止 engine、移除以 tap、恢復 AVAudioSession category 為 `.playback` + `.mixWithOthers`
- `stopRunning()` 時自動 deactivate，避免 resource leak

### 注意事項（App 層需處理）

1. **ReplayKit mic 雙重來源** — 啟用 voice chat 時，app 應關閉 `RPScreenRecorder.isMicrophoneEnabled = false`

    只讓 ReplayKit 提供 `.audioApp`，mic 由 AVAudioEngine 負責

2. **通話音訊回放** — `voiceChat` mode 只處理 mic 上鏈，下鏈（聽對方的聲音）由 app 自行管理（e.g. `AVAudioEngine` mixer node 或 system audio unit）
3. **Bluetooth 相容** — `.allowBluetooth` 保證藍牙耳機的 mic 可用於通話

---

## 2026.06.19 22:00 改動檔案總覽（追加）

| 檔案 | 修改類型 |
| --- | --- |
| `Sources/Codec/VideoCodecSettings.swift` | `maxKeyFrameIntervalDuration` 動態 apply；自 `invalidateSession()` 移除 |
| `Sources/Stream/OutgoingStream.swift` | `videoInputBufferCounts` 預設值 -1 → 5 |
| `Sources/Extension/CMVideoFormatDescription+Extension.swift`（RTMP） | `configurationBox` 加入 AVC fallback |
| `Sources/Codec/AVCDecoderConfigurationRecord.swift` | `makeFormatDescription()` 防陣列越界 |
| `Sources/Codec/HEVCDecoderConfigurationRecord.swift` | `makeFormatDescription()` 防陣列越界 |
| `Sources/Codec/VTSessionMode.swift` | HEVC profile fallback 機制；`makeSession()` 重構 |
| `RTMPHaishinKit/Sources/Extension/CMVideoFormatDescription+Extension.swift` | `makeHEVCConfigurationBox()` 實作（iOS 13+ `parameterSets`） |
| `RTMPHaishinKit/Sources/Codec/HEVCDecoderConfigurationRecord.swift` | `data` getter 完整序列化修復 |
| `RTMPHaishinKit/Sources/RTMP/RTMPFoundation.swift` | 新增 `RTMPVideoCodec.hevc = 12` |
| `RTMPHaishinKit/Sources/RTMP/RTMPMessage.swift` | HEVC 改用 CodecID=12 Legacy 格式；`isSupported`/`makeFormatDescription` 相容修復 |
| `RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift` | 新增 `serverSupportedVideoCodecs` 與 connect response 解析 |
| `RTMPHaishinKit/Sources/RTMP/RTMPStream.swift` | 新增 `ensureVideoCodecSupported(by:)`；追加 `import VideoToolbox` |
| `HaishinKit/Sources/Codec/VideoCodecSettings.swift` | 新增 `frameInterval60` 常數 |
| `HaishinKit/Sources/Codec/AudioCodecSettings.swift` | 新增 `.heAac`/`.heAacV2` 格式、`bestAacFormat`、`isDeviceSupported` |
| `HaishinKit/Sources/Codec/AudioCodec.swift` | 改進 audio format log |
| `HaishinKit/Sources/ISO/AudioSpecificConfig.swift` | 新增 `.aacPs = 29`、`AudioObjectType` 支援未知 rawValue |
| `RTMPHaishinKit/Sources/RTMP/RTMPEnhanced.swift` | `codecid` 延伸 `.heAac`/`.heAacV2` |
| `RTMPHaishinKit/Sources/RTMP/RTMPMessage.swift` | RTMPAudioMessage 新增 AAC type log |
| `Sources/Mixer/AudioRouteManager.swift` | **新增** — AVAudioSession + AVAudioEngine 管理 |
| `Sources/Mixer/MediaMixer.swift` | 新增 `setVoiceChatEnabled(_:)`、`audioRouteManager` 屬性 |

---

## 2026.06.20 00:52 AudioRouteManager 修復與完善

**檔案**: `Sources/Mixer/AudioRouteManager.swift`

### `String.hasExtension` 編譯錯誤誤修復

```swift
// ❌ String 無 hasExtension method
if Bundle.main.bundlePath.hasExtension("appex") { ... }

// ✅ 使用 NSString.pathExtension
if (Bundle.main.bundlePath as NSString).pathExtension == "appex" { ... }
```

### AVAudioSession Category 選項衝突修復

`.voiceChat` mode 與 `[.defaultToSpeaker, .allowAirPlay]` 組合會導致錯誤。
修正為最小相容組合：`[.mixWithOthers, .allowBluetooth, .allowBluetoothA2DP]`

### App Extension 崩潰防護

Extension (`.appex` bundle) 無法呼叫 `setCategory()` / `setActive()`，會直接 crash。
加入早期返回，Extension 模式下跳過所有 audio session 操作。

### `deactivate()` 音頻會話正確清理

原本：直接改 category 再 `setActive(true)`，且 `try?` 吞錯
修正：

```swift
try? session.setActive(false, options: .notifyOthersOnDeactivation)  // 先停用、通知其他 app
try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])  // 改回播放類別
try? session.setActive(true)  // 重新啟用 app 自己的會話
```

### `activate()` 重啟時清理舊狀態

重複啟用時會殘留舊 tap、engine running 狀態。開頭加入 `stopEngine()` 確保乾淨重啟。

---

## 2026.06.20 00:52 關鍵修復：AVAudioTime PTS 損壞導致音視頻不同步

**檔案**: `Sources/Mixer/AudioRouteManager.swift:43`

### 問題

```swift
// ❌ tap callback 的 time 已包含正確 sampleTime、sampleRate、hostTime
// 卻只取 hostTime 重建，導致 sampleTime=0, sampleRate=0
await mixer.append(buffer, when: AVAudioTime(hostTime: time.hostTime))
```

這導致 `AudioTime.anchor(_ time: AVAudioTime)` 初始化時：

- `sampleRate = 0`
- `sampleTime = 0`
- PTS 從 0 開始計算

而 video `CMSampleBuffer` 使用真實 `presentationTimeStamp`，兩者永遠對不上，表現為推流無聲、或音視頻嚴重不同步。

### 修復

```swift
// ✅ 直接傳遞完整的 time（已含 sampleTime、sampleRate、hostTime）
await mixer.append(buffer, when: time)
```

### 影響範圍

- 所有經由 `AudioRouteManager`（voice chat mic tap）輸入的音訊
- ReplayKit `.audioApp` / `.audioMic` 走 `CMSampleBuffer` 路徑**不受影響**
- 修復後 audio PTS 與 video PTS 同一時間基準，AV sync 正常

---

## 2026.06.20 01:29 關鍵修復：Keyframe Interval 底層約束不足

**檔案**:

- `HaishinKit/Sources/Codec/VideoCodecSettings.swift`
- `HaishinKit/Sources/Codec/VideoCodec.swift`
- `HaishinKit/Sources/Codec/VTSessionConvertible.swift`
- `HaishinKit/Sources/Extension/VTCompressionSession+Extension.swift`
- `HaishinKit/Sources/Extension/VTDecompressionSession+Extension.swift`
- `HaishinKit/Tests/Codec/VideoCodecSettingsTests.swift`

### 問題 - 硬體路徑可能沒有穩定依照秒數產生 keyframe 造成 GOP 漂移

原本只設定 `kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration`（秒數），部分 VideoToolbox encoder / 硬體路徑可能沒有穩定依照秒數產生 keyframe

導致實際 GOP 漂移，例如觀察到約 5 秒 keyframe interval。

### 修復 - 第一幀與超過 `maxKeyFrameIntervalDuration` 時主動要求 keyframe

- 保留既有 `maxKeyFrameIntervalDuration` API 語意。
- 同步派生並設定 `kVTCompressionPropertyKey_MaxKeyFrameInterval`（幀數）。
- 建立 session 與動態更新 settings 時都會重新套用 keyframe interval options。
- 在 compression path 加入 `ForceKeyFrame` 支援。
- 第一幀與超過 `maxKeyFrameIntervalDuration` 時主動要求 keyframe，避免只依賴 encoder 自行排程。
- 新增測試覆蓋預設 30fps、指定 23fps、降幀 frameInterval、停用幀數限制等情境。

### 影響範圍

- H.264 / HEVC 透過 VideoToolbox compression 的輸出。
- ReplayKit、RTMP、SRT、RTC 等走未壓縮 video sample 再編碼的路徑。
- 對已壓縮 video passthrough 路徑不主動改寫 keyframe。

---

## 2026.06.20 01:29 性能修復：Video Input Buffer 改為有界佇列

**檔案**:

- `HaishinKit/Sources/Stream/OutgoingStream.swift`
- `HaishinKit/Sources/Stream/StreamConvertible.swift`
- `RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`
- `SRTHaishinKit/Sources/SRT/SRTStream.swift`

### 問題

`setVideoInputBufferCounts(0)` 或負數時，`OutgoingStream.videoInputStream` 會退回無限制 `AsyncStream`。當 ReplayKit / camera 持續送 frame

但 encoder、actor 或網路輸出變慢時，video frame 可能在記憶體中持續堆積，造成延遲上升、記憶體壓力，嚴重時表現為卡死。

此外，RTMP / SRT 的 `MediaMixer -> Stream` video 中轉佇列原本也是 unbounded，壓力可能在進入 `OutgoingStream` 前就先累積。

### 修復

- `videoInputBufferCounts` 最小值 clamp 到 `1`。
- `OutgoingStream.videoInputStream` 永遠使用 `.bufferingNewest(videoInputBufferCounts)`。
- `StreamConvertible.setVideoInputBufferCounts(_:)` 同步 clamp，避免公開 API 傳入非法值。
- RTMP / SRT 的 mixer video 中轉 `AsyncStream` 改為 `.bufferingNewest(outgoing.videoInputBufferCounts)`。

### 行為變更

- 過載時會丟棄舊 video frame，保留最新 frame，以維持直播低延遲。
- 不再支援 video input unbounded queue。
- 音訊 queue 未在本次改動中改為 bounded，避免語音通話或直播音訊被主動丟 sample。

## 2026.06.20 08:42 RTMP 底層 Socket缺陷/性能問題

[**改動說明 CHANGES**](./Docs/CHANGELOG_RTMP_SOCKET.md)

---

## 2026.06.20 21:11 移除無效的 AudioRouteManager / Voice Chat 功能

**檔案**:

- `Sources/Mixer/AudioRouteManager.swift` — 已刪除
- `Sources/Mixer/MediaMixer.swift` — 移除 `setVoiceChatEnabled()`, `audioRouteManager` 屬性與 `deactivate()` 呼叫

### 刪除內容

1. 整個 `AudioRouteManager` class（AVAudioEngine tap 擷取麥克風）
2. `MediaMixer.audioRouteManager` 延遲屬性
3. `MediaMixer.setVoiceChatEnabled()` 公開方法
4. `stopRunning()` 中的 `audioRouteManager.deactivate()` 呼叫

### 原因

`AudioRouteManager` 在 Broadcast Extension 中完全無效：

- AVAudioSession category 無法在 extension 設定，方法直接跳過無作用
- AVAudioEngine 無法在 extension 正常啟動 input tap
- 與 `RPScreenRecorder.isMicrophoneEnabled = false` 搭配會導致麥克風音訊完全靜音

### 替代方案

直接使用 ReplayKit 提供的 `.audioMic` / `.audioApp` buffer，透過 `AudioMixer` 混合兩軌，已由 `AudioProcessor` 實作。

---

## 2026.06.20 21:11 VideoCaptureUnit AsyncStream 改為有界佇列

**檔案**: `Sources/Mixer/VideoCaptureUnit.swift`

### 改動

- `inputs` AsyncStream: `.unbounded` → `.bufferingNewest(30)`
- `output` AsyncStream: `.unbounded` → `.bufferingNewest(30)`

### 原因

原本的 unbounded 策略會讓 frame 在 consumer 慢的時候無限堆積，導致記憶體膨脹及關閉時暴衝 flush。改成保留最新 30 幀，自動丟棄舊幀，符合直播低延遲需求。

---

## 2026.06.29 10:07 修復 RTMP `createStream` 回應被忽略導致推流管線未建立

**檔案**:

- `RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift`
- `Docs/RTMP_SOCKET_DESIGN.md`

### 問題

RTMP connect 成功後，`RTMPConnection` 會從 `.handshakeDone` 轉成 `.connected`。但 `listen(_:)`

原本只在 `.handshakeDone` 狀態解析收到的 RTMP chunks

進入 `.connected` 後，socket 收到的 server 回包會直接落入 `default: break`。

因此 `createStream` command 已送出並註冊 transaction：

```text
[RTMP] debug Command sent cmd=createStream txn=2
```

但 server 回來的 `_result txn=2` 不會被解析，最後 timeout：

```text
[RTMP] error Command timeout cmd=createStream txn=2
[RTMP] error createStream: failed requestTimedOut
[RTMP] error publish: stream id is 0 after createStream
```

### 修正

`listen(_:)` 改為在 `.handshakeDone` 與 `.connected` 狀態都持續解析 RTMP chunks：

```swift
case .handshakeDone, .connected:
```

### 效果

- `createStream` 的 `_result` 可正常 dispatch 到 pending operation。
- `RTMPStream` 能取得非 0 stream id。
- publish 管線可繼續送 metadata、sequence header、audio/video messages。

---

## 2026.06.29 10:45 修復推流中途 `videoFrame = 0` 的編碼輸出停滯

**檔案**:

- `RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`
- `HaishinKit/Sources/Stream/OutgoingStream.swift`

### 問題

log 顯示 RTMP 連線與音訊仍持續工作，但 publish throughput 連續出現：

```text
videoFrames=0 videoBytes=0
```

同時前段仍有 `[VFrame]`、`[VideoProcessor] 送出MediaMixer`

這代表 ReplayKit 與 video processor 沒有停止，真正停住的是 video codec 到 RTMP 的 encoded video 輸出，不是 socket 斷線。

### 修正

- `RTMPStream` 新增 `videoInputFrames` 與 `videoStallCount`。
- status 週期中若正在 publishing、video input 有進來，但 encoded `videoFrames` 連續 3 次為 0，會重啟 video publish pipeline。
- `OutgoingStream` 新增 `restartVideoCodec()`，讓 RTMP 層可以停止並重新啟動 video codec。
- 重啟時會清除 `videoFormat`，讓後續 video sequence header 可重新送出。

### 效果

推流中途若 video encoder/output path 停住，系統可以自動復原，避免畫面永久黑掉但音訊仍繼續送出的狀態。

---

## 2026.06.29 10:45 改善 RTMP Socket 發送效能與佇列統計

**檔案**:

- `RTMPHaishinKit/Sources/RTMP/RTMPSocket.swift`
- `Docs/RTMP_SOCKET_DESIGN.md`
- `Docs/CHANGELOG_RTMP_SOCKET.md`

### 問題

RTMP message 會被切成多個 chunk。原本 socket 層逐 chunk enqueue，導致大型 video frame 或 keyframe 會放大成大量 `NWConnection.send` operation。

另外，佇列統計存在幾個問題：

- backpressure 只檢查目前 `queueBytesOut`，沒有檢查加入本次資料後是否超標。
- `AsyncStream.yield` 被 drop 或 terminated 時沒有回補 `queueBytesOut`。
- `totalBytesOut` 在 enqueue 與實際 send 完成時都累加，throughput 可能 double count。

### 修正

- `send(_ chunks:)` 與 `send(_ iterator:)` 先合併 payload，再 enqueue 一次。
- 新增共用 `enqueue(_:)`，集中處理 connected、backpressure、yield result 與 log。
- backpressure 改為 `queueBytesOut + data.count <= maxQueueBytesOut`。
- `totalBytesOut` 只在 `NWConnection.send` 完成後累加。
- `recv()` 改為 `minimumIncompleteLength: 1`，避免空 read 路徑。

### 效果

- 降低 keyframe 期間的 actor hop / AsyncStream enqueue / NWConnection callback 次數。
- queue 與 throughput log 更接近實際網路送出狀態。
- 高碼率推流時 socket 層負載更穩定。

---

## 2026.06.20 01:29 createStream 重試與錯誤傳播機制

**檔案**: `Sources/RTMP/RTMPStream.swift`, `Sources/RTMP/RTMPConnection.swift`

### 問題

`createStream()` 存在三個設計缺陷：

1. **錯誤被吞掉**：catch 後僅 `logger.error()`，不回報給呼叫方。`publish()` 只能看到 `id == 0`，無法區分 timeout、server 回空值、或其他原因。
2. **無重試機制**：`requestTimeout` (3s) 一過就永久失敗。

    若 RTMP server 短暫無回應（實際發生於內網 server）

    即使 txn=1 connect 已成功，txn=2 createStream 仍可能 timeout，導致推流完全失敗。

3. **log 誤導**：失敗後仍打 `"publish: stream created id=0"`，但 stream 根本沒建立。

### 修正

- **`createStream()` 變為 `async throws`**：錯誤不再被吞掉，向上拋給 playback/publish/reconnect 處理。
- **內建重試邏輯**：預設重試 3 次，每次間隔 500ms。可透過 `retryCount` 參數調整。
- **每次失敗 via onLog**：`connection?.log(.error, ...)` 記錄嘗試次數與錯誤細節。
- **呼叫方清理**：`publish()` / `play()` 移除多餘的 `guard id != defaultID` 檢查，直接依賴 `createStream()` 拋錯。
- **重連路徑**：`RTMPConnection` 的 `startReconnection()` 中 `createStream()` 失敗會觸發整次重連重試（由既有 `do-catch` 捕獲）。

### 效果

- RTMP server 短暫無回應時不再直接失敗，給予 3 次機會（總計 ~4.5s）。
- 錯誤細節完整傳播至 `onLog`，便於診斷。
- 重連時 createStream 失敗不會跳過該 stream（由重連迴圈重試）。

---

## 2026.07.07 02:54 StreamVideoAdaptiveBitRateStrategy 自動推導 VBV 約束

**檔案**: `Sources/Stream/StreamBitRateStrategy.swift`

### 改動

ABR 策略每次調整 `bitRate` 時，在 iOS 26.0+ 且 `bitRateMode == .variable` 的條件下，自動推導並設定 `vbvMaxBitRate`：

```swift
settings.vbvMaxBitRate = settings.bitRate * 12 / 10  // 允許 20% 瞬間超標
```

三個路徑（`.status` 回升、`.publishInsufficientBWOccured` 降速、`.reset` 復原）都會同步更新。

### 原因

VBR 模式下 encoder 在複雜場景可能瞬間噴出遠高於目標 `bitRate` 的碼率。若接收端 buffer 小，可能造成卡頓或丟幀。VBV 約束確保瞬間峰值不超過目標的 120%。

### 生效條件

- iOS 26.0+ / tvOS 26.0+ / macOS 26.0+
- `bitRateMode == .variable`
- 低於 iOS 26 的裝置改由 `dataRateLimits` 提供 1.5× 軟上限保護（所有版本皆支援）

---

## 2026.07.07 03:17 改進斷線後無法重連的防護與可觀測性

**檔案**: `Sources/Stream/StreamReadyState.swift`, `RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

### Video Stall 增加預警

`dispatch(.status)` 檢測到 `frameCount == 0` 持續 2 秒時先出 `.warn` 預警，第 3 秒才觸發 `restartVideoPipeline`：

```swift
if 2 == videoStallCount {
    await connection?.log(.warn, "video stall detected, will restart pipeline",
        detail: "stallCount=\(videoStallCount)")
}
```

### restartVideoPipeline 加入連線檢查

觸發前檢查 `connection?.connected == true`：

- 若 socket 已斷 → 跳過 restart（讓 reconnection 機制處理），出 `.warn` 說明原因
- 若 socket 正常 → 照常執行

### resumePublishing 加入連線與狀態檢查

原本 `resumePublishing` 只在 `readyState == .idle` 時靜默跳過，現在：

- `readyState != .idle` → `.warn` 記錄當前 state
- `connection?.connected == false` → `.warn` 記錄連線已斷
- `publish()` 失敗 → 透過 `connection?.log(.error, ...)` 輸出（原本只用 `logger.error`）

### StreamReadyState 加入 CustomStringConvertible

讓 `.warn` log 中印出 `idle` / `publishing` 等可讀字串，而非 raw integer。

### 效果

- 斷線後 `restartVideoPipeline` 不會再與 reconnection 互相干擾
- 管理者可在 onLog 收到 `.warn` / `.error` 訊息診斷斷線原因
- `resumePublishing` 失敗不再靜默吞錯

---

## 2026.07.07 03:17 RTMPSocket 發送路徑重寫——消除雙層 AsyncStream + Write-Combining

**檔案**: `Sources/RTMP/RTMPSocket.swift`

### 原本問題

send 路徑存在兩層獨立的 AsyncStream：

```swift
RTMPConnection.startOutputConsumer
  → AsyncStream #1 (bufferingOldest 512) → consumer Task → socket.send(data)
    → RTMPSocket.enqueue 
      → AsyncStream #2 (bufferingOldest 256) → consumer Task → NWConnection.send
```

每個 RTMP chunk 經歷：

1. actor hop 進 `RTMPSocket`
2. `AsyncStream.yield()` 排入內部佇列
3. consumer Task 喚醒 (`for await`)
4. `withCheckedThrowingContinuation` 橋接
5. `NWConnection.send` 送出
6. callback 觸發 resume continuation

Keyframe 可拆成上百個 chunk → 上百次上述循環，actor hop、task context switch、continuation bridge 的累積開銷可觀。

### 修正

**移除 `RTMPSocket` 內部的 AsyncStream 與 consumer Task**，改用 Write-Combining buffer：

```swift
private var sendBuffer = Data()
private var isSending = false

func send(_ data: Data) {
    // ... backpressure / connected guards ...
    sendBuffer.append(data)
    queueBytesOut += data.count
    if !isSending {
        flushSendBuffer()
    }
}

private func flushSendBuffer() {
    let data = sendBuffer
    sendBuffer.removeAll(keepingCapacity: true)
    isSending = true
    connection.send(content: data, completion: .contentProcessed { error in
        Task { await self.didSend(data, error: error) }
    })
}

private func didSend(_ data: Data, error: Error?) {
    totalBytesOut += data.count
    queueBytesOut = max(0, queueBytesOut - data.count)
    isSending = false
    if !sendBuffer.isEmpty {
        flushSendBuffer()   // 發送期間累積的資料合併成下一包
    }
    if let error { close(error as? NWError) }
}
```

### 行為

- **Write-Combining**：`NWConnection.send` 還在進行時，後續到達的 chunk 自動累積在 `sendBuffer`。完成回呼檢查 buffer，非空則一次 flush 全部
- **零 latency 增加**：沒有定時器。空閒時 chunk 立刻 flush；高吞吐時自動批次
- **不再有 AsyncStream/yield/consumer Task 開銷**：資料從 RTMPConnection 的 output AsyncStream 直接進 buffer → `NWConnection.send`

### 效果 - 高碼率推流時 `NWConnection.send` 呼叫次數降低

- 高碼率推流時 `NWConnection.send` 呼叫次數從 **chunk 數**降到 **並行 send 批次數**（通常減少 10~50 倍）
- 消除 consumer Task 的 `for await` context switch
- 消除 `withCheckedThrowingContinuation` per-chunk 橋接
- 低碼率 / 音訊 chunk 行為不變（立刻送出）

---

## 2026.07.15 02:09 HEVC Profile 自動降階（Fallback）機制

**檔案**:

- `Sources/Codec/VideoCodecSettings.swift`
- `Sources/Codec/VTSessionMode.swift`

### 問題

HEVC 編碼需要硬體支援特定的 profile level：

- **Main** — A9+（iPhone 6s 以上）
- **Main10**（10-bit）— A12+（iPhone XS 以上）
- **Main42210**（4:2:2 10-bit）— A13+（iPhone 11 以上）

當 `profileLevel` 設為裝置不支援的 HEVC profile（例如在 A11 裝置上設 `Main10_AutoLevel`），`VTCompressionSession`

建立或 `VTSessionSetProperty` 會直接失敗。

原先的錯誤被 `catch` 吞掉後只出 warn log，session 保持 nil，後續所有 video frame 都被丟棄 — 表現為 HEVC 完全無法工作。

### 修復

1. **`VideoCodecSettings.hevcProfileTiers`** — 定義 HEVC profile 由高至低的階層
2. **`VideoCodecSettings.hevcFallbackChain(for:)`** — 根據使用者請求的 profile 回傳降階鏈（例如 `Main42210` → `Main10` → `Main`）
3. **`VTSessionMode.makeSession()`** — HEVC 格式時依序嘗試降階鏈中的每個 profile，直到其中一個成功建立 session

```swift
// 使用者請求 Main10，A11 裝置不支援 → 自動降階至 Main
let chain = VideoCodecSettings.hevcFallbackChain(for: "HEVC_Main10_AutoLevel")
// → ["HEVC_Main10_AutoLevel", "HEVC_Main_AutoLevel"]
```

### 行為

- 成功降階時以 `logger.info` 記錄實際使用的 profile
- 所有 profile 都失敗則拋出最後一個錯誤
- H.264 路徑不受影響（維持原有行為）
- 不影響 `profileLevel` 屬性的值，僅在 session 建立時覆寫 VT option

---

## 2026.07.15 02:09 E-RTMP HEVC 修復：HEVC Sequence Header 無法送出

**檔案**:

- `RTMPHaishinKit/Sources/Extension/CMVideoFormatDescription+Extension.swift`
- `RTMPHaishinKit/Sources/Codec/HEVCDecoderConfigurationRecord.swift`

### 問題：`makeHEVCConfigurationBox()` 為空 stub

HEVC Encoder 輸出 `CMSampleBuffer` 時，VT 的 format description **不一定**包含 `hvcC` extension atom。

此時 `configurationBox` 走 fallback 路徑 `makeHEVCConfigurationBox()`，但該函數直接 `return nil`。

後果：

- `RTMPVideoMessage(streamId:timestamp:formatDescription:)` 因 `configurationBox` 為 nil → 建構子回傳 nil
- HEVC **sequence header 從未送出**
- receiver 收不到 `HEVCDecoderConfigurationRecord`，無法解碼任何 HEVC 幀
- 表現為全黑畫面或串流無效

### 問題：`HEVCDecoderConfigurationRecord.data` getter 不完整

寫入序列化時僅寫 `configurationVersion`（1 byte），其餘 20+ 個欄位以及 VPS/SPS/PPS NALU array 全部遺失。
影響：

- `makeHEVCConfigurationBox()` 即使正確建構 record，呼叫 `record.data` 回傳的資料也無法被 decoder 解析
- 任何重新序列化 HEVC config record 的情境（parse-then-write）都會產出損毀輸出

### 修復

**`HEVCDecoderConfigurationRecord.data`** — 完整實作 serialization，順序與欄位對應 ISO/IEC 14496-15 8.3.3.1.2：

```log
configurationVersion          (1 byte)
general_profile_space/tier/idc (1 byte, packed)
general_profile_compatibility  (4 bytes)
general_constraint_indicator   (6 bytes: UI32 + UI16)
general_level_idc              (1 byte)
min_spatial_segmentation_idc   (2 bytes, lower 12 bits)
parallelismType                (1 byte, lower 2 bits)
chromaFormat                   (1 byte, lower 2 bits)
bitDepthLumaMinus8             (1 byte, lower 3 bits)
bitDepthChromaMinus8           (1 byte, lower 3 bits)
avgFrameRate                   (2 bytes)
constantFrameRate + temporal   (1 byte, packed)
numOfArrays                    (1 byte)
[
  nalUnitType | 0xC0           (1 byte)
  numNalus                      (2 bytes)
  [nalUnitLength + nalUnitData] (repeated per NALU)
] (repeated per array entry)
```

**`makeHEVCConfigurationBox()`** — 使用 `CMFormatDescription.parameterSets`（iOS 13+）提取 VPS/SPS/PPS

填入 `HEVCDecoderConfigurationRecord` 後回傳 `record.data`。

```swift
// 遍歷 parameterSets 中的每個 NAL unit data：
// 根據 HEVC NAL unit header 的 nal_unit_type 分類後填入 record.array
```

### 行為

- 優先路徑（format description 有 `hvcC` extension atom）不變
- Fallback 路徑現在正確產生 hvcC box
- 需要 iOS 13+（使用 `CMFormatDescription.parameterSets` 屬性，無版本疑慮）

### `RTMPVideoMessage` HEVC 封包格式修正

**問題**: HEVC 影片封包使用 E-RTMP v2 ExVideoHeader 格式（`0x80 | frameType<<4 | packetType` + FourCC `hvc1`）

但 SRS 5.x / Oryx 5 只支援 CodecID=12 的 Legacy 擴展格式。

**症狀**: SRS 5 回 `drop unknown header video, bytes[0]=0xa1` — 因為 ExVideoHeader 的 bit 7 (isExHeader=1)

讓 legacy FrameType 檢查（預期 1-5）失敗。

**修復**: HEVC 改用 CodecID=12 的 Legacy 擴展格式（與 AVC 相同結構）：

```log
Byte 0: FrameType(4) | CodecID(12 = 0x0C)
Byte 1: PacketType (0=seq, 1=nal)
Bytes 2-4: CompositionTime (SI24)
Data: hvcC box / HEVC NALUs
```

同時 `RTMPVideoMessage.isSupported` 與 `makeFormatDescription()` 增加 CodecID=12 的判斷路徑，確保接收端也能正確解析兩種格式。

### `frameInterval60` 新增

補上缺少的 60fps 對應常數：

```swift
public static let frameInterval60 = (1 / 60) - 0.001
```

---

## 2026.07.15 13:07 Server Codec Capability 偵測與自動降級

**檔案**:

- `RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift`
- `RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

### 問題

當 client 設定 HEVC 編碼推流時，若目標 server（如 Twitch）不支援 HEVC，會因為 server 無法解碼而導致連線異常或串流不可播放。原本 library 完全沒有檢查 server 端是否支援所選 codec。

### 修復

**`RTMPConnection.serverSupportedVideoCodecs`** — connect 回應自動解析 server 的 `videoFourCcInfoMap`：

```swift
// 儲存 server 宣告支援的 video codec FourCC 集合
public private(set) var serverSupportedVideoCodecs: Set<String> = []
```

`_result` 處理時從 AMF response 的 `videoFourCcInfoMap`

物件提取 key（如 `hvc1`、`av01`、`vp09`）

僅保留 `canDecode` 旗標（value & 0x02 != 0）的 codec。

不支援時出 warn log：

```log
[WARN] Server does NOT support HEVC/hvc1, will fallback to H.264
```

**`RTMPStream.ensureVideoCodecSupported(by:)`** — 提供流層自動降級方法：

```swift
@discardableResult
public func ensureVideoCodecSupported(by connection: RTMPConnection) async -> Bool
```

- 檢查 `connection.serverSupportedVideoCodecs` 是否包含 `hvc1`
- 若不包含且當前設定為 `.hevc` → 自動切換為 `.h264`，profile 設 `High_AutoLevel`
- 回傳 `false` 表示發生降級

### 使用方式

在 connect 成功後呼叫：

```swift
if let conn = rtmpConnection {
    let supported = await rtmpStream.ensureVideoCodecSupported(by: conn)
    if !supported {
        RPConfig.shared.state.videoCodec = "H264"
        await applyAllVideoSettings(width: width, height: height)
    }
}
```

---

## 2026.07.18 02:01 HE-AAC v1/v2 支援與自動降級

**檔案**:

- `HaishinKit/Sources/Codec/AudioCodecSettings.swift`
- `HaishinKit/Sources/ISO/AudioSpecificConfig.swift`
- `HaishinKit/Sources/Codec/AudioCodec.swift`
- `RTMPHaishinKit/Sources/RTMP/RTMPEnhanced.swift`
- `RTMPHaishinKit/Sources/RTMP/RTMPMessage.swift`

### 新增格式

`AudioCodecSettings.Format` 新增兩種高效 AAC 格式：

| 格式 | CoreAudio FormatID | AudioObjectType | 說明 |
| --- | --- | --- | --- |
| `.aac` | `kAudioFormatMPEG4AAC` | 2 (AAC LC) | 標準 AAC |
| `.heAac` | `kAudioFormatMPEG4AAC_HE` | 5 (SBR) | HE-AAC v1 (AAC+SBR) |
| `.heAacV2` | `kAudioFormatMPEG4AAC_HE_V2` | 29 (PS) | HE-AAC v2 (AAC+SBR+PS) |

### Device 支援偵測（三層檢測）

`AudioCodecSettings.Format.isDeviceSupported` 依序嘗試三種方式檢查 HE-AAC 是否可用：

1. **iOS 17+** → `AVAudioApplication.shared.supportedAudioFormats`
2. **Fallback** → `AVAudioSession.sharedInstance().availableEncoders`
3. **最後防線** → `AudioConverterNew` 使用 **stereo (2ch) + 44.1kHz** 測試編碼器是否回應 `noErr`

```swift
package static func isAacFormatSupported(_ formatID: AudioFormatID) -> Bool {
    if #available(iOS 17.0, tvOS 17.0, macOS 14.0, watchOS 10.0, *) {
        return AVAudioApplication.shared.supportedAudioFormats.contains { $0.formatID == formatID }
    }
    if AVAudioSession.sharedInstance().availableEncoders.contains(where: { $0.formatID == formatID }) {
        return true
    }
    // AudioConverterNew with 2ch stereo test
    ...
}
```

> 原本用 mono (1ch) + `mFramesPerPacket: 1024` 測試，HE-AAC 需要 stereo 才能啟用，所以一直回 false。

### 自動降級鏈

`AudioCodecSettings.bestAacFormat` 依序嘗試 `heAacV2 → heAac → aac`，只回傳 device 真正支援的格式：

```swift
public static var bestAacFormat: Format {
    for format in preferredAacFormats {
        if format.isDeviceSupported { return format }
    }
    return .aac
}
```

### RTMP 相容性

HE-AAC v1/v2 在 RTMP 中使用與 AAC 相同的 CodecID (10)，差異僅在 AudioSpecificConfig 中的 `AudioObjectType`。接收端會自動根據 ASC 判斷實際格式。

### Log 輸出

- `AudioCodec` 建立 converter 時輸出 `audio: format=HE-AAC v2 (AAC+SBR+PS) input=... output=...`
- `RTMPAudioMessage` 送出 sequence header 時輸出 `audio: AAC sequence header type=29 freq=... ch=...`

---

## 2026.07.21 17:43 VIDEO/AUDIO 管線傳遞設計修正

詳細設計與架構說明請見 [Docs/OUTGOING_PIPELINE_REDESIGN.md#9-管線傳遞設計修正2026-07-月](Docs/OUTGOING_PIPELINE_REDESIGN.md#9-管線傳遞設計修正2026-07-月)。

- 移除 `RTMPConnection.outputContinuation` bound → `.bufferingNewest(256)`（有限 latency）
- 新增 `MediaMixerOutputBridge` — 消除 `nonisolated(unsafe)` + 每幀 `Task{}`
- `DispatchQueue` pacing — 消除 frame burst 造成撕裂
- Byte-based buffer 控制 — `maxVideoBufferBytes` + 自動計算幀數
- Audio stall 檢測 — `restartAudioPipeline()` 對稱 video
- `setVideoInputBufferCounts(-1)` 支援自動模式
- `maxFrameDelayCount` — 限制 VT 內部 buffer，減少 live latency
- `adaptiveFrameThrottle` 改用雙重檢測：`numberOfPendingFrames`（支援時）+ encode 速率 fallback（實際編碼 < 25fps 時降頻）

    解決部分裝置 pending frames 不可靠問題

- `allowTemporalCompression` 可設 `false` — 防止 VT 因壓力主動丟幀
- `dataRateLimits` VBR 模式自動啟用（不再依賴使用者設定），防止 bitrate 暴衝
- A/V sync on restart — pipeline 重啟後同步 audio/video 時間戳，防止音畫不同步
- `RTMPTimestamp.invalidSequence` 不再 throw → resync 取代 silent drop，消除 DTS 空洞
- `VideoCodec` 錯誤自動 session recovery + progressive backoff（VT 失敗後逐步降 fps）
- `h264EntropyMode` — 可設 `"cavlc"` 降低 VT GPU 負載，throttle 觸發時自動切換
- 移除 `videoDecodeOrder` — CTO 改用 `videoTimestamp.updatedAt`（DTS），消除 DTS/PTS 反轉
- `checkFrameRate()` 自鎖修復 — throttled 時不再觸發降頻
- `MediaMixerOutputBridge.finish()` 同步化 — 避免 pipeline restart 時 DispatchQueue 非同步造成 continuation race → 12 秒卡死

## 2026.08.06 20:09 adaptiveFrameThrottle 重新設計（drop-ratio 閘控）

**檔案：** `HaishinKit/Sources/Codec/VideoCodec.swift`, `HaishinKit/Sources/Codec/VideoCodecSettings.swift`

**問題：** v31 的漸進式 throttle 以 `frameInterval`（PTS 間距過濾）作為調節旋鈕，有下列缺陷：

- **Baseline 污染 + 階梯式下修**：baseline 由牆鐘 `Date()` 在「通過過濾的幀」上做 EMA。throttle 介入後量到的間隔混入過濾空窗 + encode 延遲，基準被拉低；

    間歇性負載下每輪 overload 都從被污染的 baseline 再降 10%，長期待在 20fps floor。

- **牆鐘 vs PTS 不一致**：決策變數是牆鐘 EMA，過濾條件是 PTS；CPU 爭用時牆鐘間隔暴漲，把 thread 調度抖動誤判成編碼過載。
- **節拍不均勻**：10% 步進（60→54→48.6→...）配 PTS 相位丟幀，step 邊界節拍不規則；恢復時 20fps 瞬間跳回 60fps，動作恢復那一刻 stutter 明顯。
- **狀態洩漏**：`resetSessionState()` / `stopRunning()` 不重置 `frameInterval`，重連或 settings 熱更新後帶舊的 throttled 值。
- **違反 #53 原則**：frameInterval 是品質旋鈕，不該被自適應機制寫入。

### 新設計：pre-encode drop-ratio 閘控（不碰 frameInterval）

- 唯一狀態：`dropRatio: Int`（每 N 幀收 1 幀，1 = 全收）+ `frameCounter` + `lastThrottleTime`。
- **信號**：只讀 `numberOfPendingFrames`（encoder backlog 的 ground truth），刪除牆鐘 EMA（`smoothedFrameInterval`/`lastFrameTime`）。
- **hysteresis**：
  - 上調：`pending > highThreshold`（`maxFrameDelayCount` 或 `ceil(expectedFrameRate/12)`）→ `dropRatio += 1`，步間 ≥500ms。
  - 下調：`pending < lowThreshold`（= highThreshold/2）→ `dropRatio -= 1`，回到 1 全速。
  - 高低閾值間隙即去彈跳；500ms 步間下限防震盪。
- **丟幀**：`useFrame()` 用 `frameCounter % dropRatio == 0` 均勻取樣，PTS 原封不動 → 輸出為乾淨的 60/N fps（60→30→20→15），無 step 邊界節拍不均，DTS 遞增。
- **上限**：`maxDropRatio = ceil(expectedFrameRate/15)`（60fps → 4，即 15fps 下限）。
- **Encoder error backoff**：`dropRatio *= 2`（cap 同上限），不再寫 frameInterval。
- **狀態重置**：`resetSessionState()` / `stopRunning()` 都重置 `dropRatio = 1`。
- `frameInterval` 僅剩用戶手動設定會寫。

**與 v31 的差別對照表：**

| | v31（漸進式 throttle） | v32（drop-ratio 閘控） |
| --- | --- | --- |
| 調節旋鈕 | `frameInterval`（PTS 間距） | `dropRatio`（每 N 幀取 1） |
| 信號 | 牆鐘 EMA + pending | 僅 `numberOfPendingFrames` |
| 步進 | 10% 遞減（60→54→48.6→...） | 整數比（60→30→20→15） |
| 節拍 | step 邊界不均勻 | 均勻取樣，PTS 不變 |
| 狀態 | 6 個變數 | 3 個變數 |
| 洩漏 | 重連/熱更新帶舊值 | reset 清乾淨 |

**預設保持 `false`** — 實驗性功能，用戶可透過 `setReconnectEnabled` 或建構子啟用。

## 2026.07.29 01:08 adaptiveFrameThrottle 重新設計（漸進式 throttle）

**檔案：** `HaishinKit/Sources/Codec/VideoCodec.swift`

**問題：** 舊設計觸發時直接 60→30 腰斬，僅有兩種狀態；仰賴 `inputTimestamps`/`encodeTimestamps` 等 4 個追蹤變數

`applyCavlcIfNeeded()` 切換 CAVLC 後永不恢復，品質永久降級；`checkFrameRate()` 捆綁 encode 速率回退路徑過於間接。

**修改：**

- **移除** `setProportionalThrottle()`、`checkFrameRate()`、`applyCavlcIfNeeded()` 與相關 4 個狀態變數
- **新 `updateAdaptiveFrameInterval()`**：
  - 降速：`numberOfPendingFrames > threshold` 時每次 drop 15%（60→51→43→...），間隔至少 500ms，下限 15fps
  - 恢復：連續 30 次 clear check 後升 10%，接近 60fps 時完全歸零
  - 僅 `clearStreak` + `lastThrottleTime` 兩個狀態變數
- CAVLC 不再自動切換，留給用戶自行設定 `h264EntropyMode`
- Encoder error backoff 簡化（`clearStreak` 歸零 + fps 對半降）

**預設保持 `false`** — 實驗性功能，用戶可透過 `setReconnectEnabled` 或建構子啟用。

### `maxFrameDelayCount` 自動計算支援

**用途：** 控制 VT 編碼器內部佇列可暫存多少幀再開始丟幀。設越小則 live latency 越低（encoder 不會囤積太多未編碼幀）

但 encoder 來不及處理時會直接丟幀。適合直播場景建議設 `2`，預設 `nil` 由 VT 自行決定。

**`nil` / `≤0` 自動計算：** 當 `maxFrameDelayCount` 未設定或設為 ≤0（含 `-1`）時，VT 端不設此屬性（使用 VT 預設），throttle threshold 改為自動推導：

```swift
threshold = ceil(expectedFrameRate / 12)
```

| expectedFrameRate | threshold | 等於多少 ms 緩衝 |
| --- | --- | --- |
| 60 | 5 | ~83ms |
| 30 | 3 | ~100ms |
| 24 | 2 | ~83ms |
| nil（預設） | 5 | 同 60fps |

手動設正數（如 `2`）則 VT 和 throttle 都使用該值。

### 新增 VT 效能調節參數：`PrioritizeEncodingSpeedOverQuality` + `ReferenceBufferCount`

**檔案：** `HaishinKit/Sources/Codec/VTSessionOptionKey.swift`, `VideoCodecSettings.swift`

**用途：** 提供更細粒度的 GPU/CPU 與壓縮效率取捨控制，搭配 `h264EntropyMode` (CABAC/CAVLC) 使用。

**修改：**

- 新增 `prioritizeEncodingSpeedOverQuality: Bool`（預設 `false`）
  - 設 `true` 時 VT 採用更快編碼路徑（簡化 motion search），適合遊戲串流等 GPU 吃重場景
  - 代價：同視覺品質下 bitrate 略升
- 新增 `referenceBufferCount: Int?`（預設 `nil`）
  - 控制 VT 保留多少幀作為 motion compensation 參考
  - `nil` = VT 預設（約 4-5），設 `2`-`3` 可降 GPU/memory 頻寬
  - 代價：壓縮率略降

**兩項均在 `makeOptions()` 和 `apply()` 中生效，可在 runtime 動態切換不須重建 session。**

### 移除 VideoCodec 的 NotificationCenter observers + 簡化 stall detection

**檔案：** `HaishinKit/Sources/Codec/VideoCodec.swift`, `RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

**問題：**

- `VideoCodec` 註冊了 `AVAudioSession.interruptionNotification` 和 `UIApplication.willEnterForegroundNotification`

    但這兩個事件不會讓 VT session 失效，handler 無故砍掉 session 造成自我干擾

- Audio/video stall detection 各自獨立計數，同時觸發時彼此 cancel 對方的 task，造成無窮 restart 循環（task 活不過一輪 status check）
- `VideoCodec` 沒有 `deinit`，observer 可能 crash dangling pointer

**修改：**

- **移除所有 `NotificationCenter` observer** — `VideoCodec` 不再自行監聽 foreground/interruption 事件
  - camera restart 後 `inputFormat.didSet` 已自動重建 session，無須手動介入
  - 移除 `didAudioSessionInterruption`、`applicationWillEnterForeground` handler 及對應的 add/remove
- **合併 audio/video stall detection** — 移除獨立的 `audioStallCount` 檢查，只保留 `videoStallCount` 統一判斷 pipeline 是否卡住
  - `restartVideoPipeline()` 重置 `audioStallCount` 和 `videoStallCount`
  - 避免同一 dispatch 中 video restart 後 audio restart 立刻 cancel 新 task
- **VideoCodec 診斷 log 改走 `onLog` callback** — 透過 `connection?.log()` 路徑輸出，會出現在 user 的 log 檔案中
  - `VideoCodec creating new session`、`pending frames = N` 等改由 `onLog` 傳遞
  - 新增 `setVideoCodecLogHandler()` 在 OutgoingStream 層級

---

- `RTMPHaishinKit/Sources/RTMP/MediaMixerOutputBridge.swift`（新增）
- `HaishinKit/Sources/Stream/OutgoingStream.swift`
- `HaishinKit/Sources/Stream/StreamConvertible.swift`
- `RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`
- `RTMPHaishinKit/Sources/RTMP/RTMPConnection.swift`
- `RTMPHaishinKit/Sources/RTMP/RTMPSocket.swift`
- `HaishinKit/Sources/Codec/VideoCodec.swift`
- `HaishinKit/Sources/Codec/VideoCodecSettings.swift`
- `RTMPHaishinKit/Sources/RTMP/RTMPTimestamp.swift` — 移除 `syncToUpdatedAt`

---

## 2026.07.21 17:43 音訊管線恢復：AVAudioSession 路由變更監聽 + Audio Stall 偵測

**檔案**: `HaishinKit/Sources/Mixer/MediaMixer.swift`, `RTMPHaishinKit/Sources/RTMP/RTMPStream.swift`

### 背景 - 可能發生音訊路由變更

當 App 切換 `AVAudioSession.mode`（如 `.default` ↔ `.voiceChat`）或音訊路由變更（插拔耳機、藍牙連接），iOS 音訊硬體會重配置。這可能導致兩層問題：

1. **Capture 層**：`AVCaptureSession` 的音訊連接中斷
2. **Codec 層**：`AudioCodec` 內部的 `AVAudioConverter` 進入無效狀態，`convert()` 靜默回傳 `.noDataNow` 或 `.error`

原本 `restartAudioPipeline()` 是**死代碼**——從未被呼叫。`audioStallCount` 只在 `else` 分支中被重置，沒有遞增邏輯。

### 雙層防護

#### 第一層：即時路由變更處理（MediaMixer）

`MediaMixer.swift:435` — 新增 `didAudioSessionRouteChange(_:)`，監聽 `AVAudioSession.routeChangeNotification`：

```swift
@available(tvOS 17.0, *)
private func didAudioSessionRouteChange(_ notification: Notification) {
    switch reason {
    case .oldDeviceUnavailable, .newDeviceAvailable, .routeConfigurationChange:
        audioIO.reset()
        session.startRunningIfNeeded()
        logger.info("Audio pipeline reset after route change: \(reason.rawValue)")
    default:
        break
    }
}
```

`AudioCaptureUnit.reset()` 做完整清理：

1. 卸除所有 capture devices，保存 device 與 track 對應
2. 重新建立 `AudioMixer`（含新的 `AVAudioConverter`，解決 resampling converter 卡死）
3. 以新 mixer 的 `AudioDeviceUnitDataOutput` 重新建立 `AudioDeviceUnit` 並附接回 session

- 在 `startRunning()` 中一併註冊 subscription，與 `interruptionNotification` 共用 `subscriptions` 陣列
- `stopRunning()` 已包含 `subscriptions.forEach { $0.cancel() }` 清理所有 notification task

#### 第二層：Audio Stall 偵測（RTMPStream）

`RTMPStream.swift:1025` — 在 `dispatch(_:)` 中新增音訊 stall 分支：

```swift
} else if !restartedVideoPipeline, readyState == .publishing, audioInputFrames > 0, audioSentFrames == 0 {
    audioStallCount += 1
    if 3 <= audioStallCount {
        await restartAudioPipeline(reason: "audio input active (\(audioInputFrames) frames) but no compressed output")
    }
} else {
    videoStallCount = 0
    audioStallCount = 0
}
```

- 條件：`audioInputFrames > 0`（PCM 有到達 RTMPStream）但 `audioSentFrames == 0`（壓縮端無產出）
- 連續 3 個 interval（~3 秒）觸發 `restartAudioPipeline()`
- 重啟流程：`stopPublishTasks()` → `outgoing.restartAudioCodec()` → `audioFormat = nil` → `startPublishTasks()`

### 兩層的關係

| 情況 | 第一層（routeChange） | 第二層（stall） |
| ------ | :-: | :-: |
| 語音模式切換 → capture 中斷 | ✅ 即時重接 | 備援 |
| 語音模式切換 → AVAudioConverter 損毀 | ❌ 無效 | ✅ ~3s 重啟 codec |
| `routeChangeNotification` 未觸發 | ❌ 無效 | ✅ 備援恢復 |
| 耳機插拔 / 藍牙連接 | ✅ 即時重接 | 備援 |

### 改動檔案總覽 - 新增 audio stall 檢測分支

| 檔案 | 修改類型 |
| ------ | --------- |
| `HaishinKit/Sources/Mixer/MediaMixer.swift` | 新增 `didAudioSessionRouteChange()`、route 通知註冊、`deinit` 清理 |
| `RTMPHaishinKit/Sources/RTMP/RTMPStream.swift` | 新增 audio stall 檢測分支，啟用 `restartAudioPipeline()` |
