# 影片管線診斷

將每個診斷值對回實際的處理階段。

## 首次發布與首幀

從 RTMPConnection 的 onLog 取得 PublishStartup 與 VideoCodec 事件。以同一串流的 `generation` 分組，按 `uptime`（系統啟動後秒數）排序，非同步日誌可能晚到。一般發布從 `PublishConfirmed` 開始，管線重啟則是 `PipelineRestart`。

- `VideoSession event=start` 記錄啟動基準。比較 `FirstVideoInput`、`FirstVideoFiltered` 與 `FirstVideoAccepted` 的 `ptsMinusStartMs`。負值表示影格時間早於啟動基準。僅在時間基準相同時可直接比較。
- `FirstVideoDropped` 表示 VideoToolbox 同步回報丟幀。`FirstVideoAccepted` 表示提交時未同步丟棄，實際編碼結果另看 `First encoded video`。
- `VideoHeaderQueued` 應先於 `FirstKeyframeQueued`。`AudioHeaderFailed` 以 build 或 enqueue 區分原因，持續失敗時每 256 次再報。成功後看 `AudioHeaderQueued` 的重試數與 `FirstAudioQueued`。同一條連線重啟 Codec 時，相同音訊格式可沿用已送出的設定。
- Queued 只表示串流佇列接收。Socket 傳送完成需另查 `Socket first media send completed`，接收端解碼仍須另外驗證。

## 取得入口

使用 RTMPHaishinKit 時，呼叫串流的 `videoPipelineSnapshot()`；它是 `nonisolated` 同步方法，不必等待
RTMP／Mixer actor，內部仍會短暫取得統計鎖，並非完全無鎖。回傳 `VideoPipelineSnapshot` 包含原始影像佇列、
編碼事件、RTMP 出站事件及背壓計數。建議 UI 每 5 秒取樣並保留前次結果，不逐幀產生日誌。

僅使用 Mixer 時，可呼叫 `MediaMixer.videoPipelineSnapshot() -> VideoMixerSnapshot`。舊的文字方法
`videoPipelineDiagnostics()` 仍保留，但新介面應使用結構化資料。

```swift
import Foundation
import HaishinKit
import RTMPHaishinKit

// stream 為既有的 RTMPStream；previous 跨取樣保存於宿主的採集器。
var previous: VideoPipelineSnapshot? = nil
let current = stream.videoPipelineSnapshot()
print(current.summary(since: previous))

// 佇列速率：各讀取端自行保存前次快照；讀取不會重設底層統計。
let rates = current.encoderInput.queue?.rates(since: previous?.encoderInput.queue)
let inputFPS: Double? = rates?.inputFPS
let outputFPS: Double? = rates?.outputFPS
let callbackIdle = current.encoder?.idle(for: .encoderCallback)
previous = current

// 快照遵循 Codable／Sendable，可包進既有 Socket 訊息。
let data = try JSONEncoder().encode(current)
let restored = try JSONDecoder().decode(VideoPipelineSnapshot.self, from: data)
```

`previous` 型別為 `VideoPipelineSnapshot?`，初值 `nil`，每次計算後以本次快照替換。JSON 可包進既有 Socket
訊息；主 App 必須自行新增解碼／顯示接線，本 API 不會自動傳送。建議固定計時器取樣（無影格也繼續），同一時間只
允許一個採集工作，UI 保留固定長度歷史；RTMP 內建日誌在推流開始及之後每 5 秒採集，停止時記錄最後快照。

## 階段對照

| 欄位 | 對應位置 | 不能據此推論 |
| --- | --- | --- |
| mixer.input／output | Mixer 的輸入與輸出佇列 | GPU 或編碼已完成 |
| bridgeReceived／pressureDrops | Mixer 回呼交接至 RTMPStream 的橋接器 | 所有收到影格都進入編碼器 |
| encoderInput | 原始影格等待編碼的佇列 | 編碼成功 |
| encoder | 編碼器提交、回呼與交付事件 | RTMP 已接受 |
| output | RTMP 訊息建立、入列及連線層接受事件 | socket 傳送完成或伺服器收到 |

`encoderSubmitted` 表示提交階段，`encoderCallback` 表示收到編碼回呼，`encoderDelivered` 表示編碼器向下游交付。
`encodedReceived` 是 RTMPStream 接到編碼結果；`videoQueued` 是輸出佇列接受，`connectionVideoAccepted` 是連線層
接受輸出。這些事件描述不同位置，不能全部當成「送出 FPS」。

socket 本機完成資訊需另外呼叫 `RTMPConnection.transportDiagnostics()`；其 `completedBytes` 也不代表遠端已解碼。

## 頂層回傳欄位

目前 `schemaVersion = 4`。型別均遵循 `Codable`、`Sendable`。`encoder`／`output`／`encoderHealth`／`encoderPressure` 為可選欄位，舊版 JSON 缺少時可解碼為 `nil`。

| 欄位 | 型別 | 意義 |
| --- | --- | --- |
| schemaVersion | Int | JSON 格式版本 |
| sampledAt | Double | 單調時鐘秒數 |
| mixer | VideoMixerSnapshot? | Mixer 輸入／輸出；尚無影格回呼或 Mixer 已釋放時可能為 nil |
| encoderInput | VideoQueueStageSnapshot | 編碼前的原始影像佇列 |
| bridgeReceived | Int | 橋接層收到的影格累計數 |
| pressureDrops | Int | 橋接層因網路背壓捨棄的影格累計數 |
| lastPTS | Double? | 最後橋接影格的有效非負 PTS；無資料時 nil |
| encoder | VideoPipelineEventsSnapshot? | 編碼器事件 |
| output | VideoPipelineEventsSnapshot? | RTMP 出站事件 |
| encoderHealth | VideoEncoderHealth? | VT 狀態、pending frames 與事件摘要 |
| encoderPressure | VideoEncoderPressureSnapshot? | 送交／回呼／交付、積壓與延遲的組合判讀 |

`VideoMixerSnapshot` 的 `input`、`output` 均為 `VideoQueueStageSnapshot`。

## 佇列階段與佇列內容

| 階段欄位 | 型別 | 意義 |
| --- | --- | --- |
| availability | String enum | available、unavailable、ownerLockBusy |
| generation | UInt64? | 該階段佇列世代；鎖忙碌時可能未知 |
| missingDrops | Int? | 在尚無佇列時送入的累計影格數 |
| queue | VideoQueueSnapshot? | 未建立或鎖忙碌時為 nil |

`available` 表示能讀到快照，不代表佇列正在工作；應另查 `closed`。

| 佇列欄位 | 型別／單位 | 意義 |
| --- | --- | --- |
| id | UUID | 每個佇列實例的唯一識別 |
| sampledAt | Double／秒 | 該佇列實際取樣時間 |
| received / consumed | Int | 送入／交給消費端的累計幀數 |
| queued | Int／幀 | 目前保留的影格數 |
| bytes / byteLimit / peakBytes | Int／位元組 | 目前用量／預算／歷史峰值 |
| maxAge | Double／秒 | 最長允許停留時間 |
| manualFrameLimit | Int?／幀 | 手動額外幀數上限，nil 為自動 |
| oldestAge | Double／秒 | 最舊保留影格的年齡，空佇列為 0 |
| maxWait | Double／秒 | 已取出影格的歷史最長等待時間 |
| capacityDrops | Int | 容量或手動幀數限制淘汰數 |
| expiredDrops | Int | 逾時淘汰數 |
| oversizedDrops | Int | 單幀超過預算的拒收數 |
| closedDrops | Int | 關閉後送入的拒收數 |
| shutdownDrops | Int | finish 時釋放的待處理幀數 |
| inputIdle / outputIdle | Double?／秒 | 距離最後輸入／交付的時間；從未發生則 nil |
| closed | Bool | 佇列是否已關閉 |

`rates(since:) -> VideoQueueRates?` 回傳 `inputFPS`、`outputFPS`（Double）。不同 UUID、沒有前次快照、時間未遞增或
計數倒退時回傳 nil。不要把 nil 顯示成 0 FPS。

快照不裁減逾時影格，保留停滯證據；因此 `oldestAge` 可以超過 `maxAge`。`maxWait` 是歷史峰值，不代表目前卡住。
佇列 bytes 不等於擴展程序常駐記憶體，更不能直接加總成程序用量。

## 編碼與出站事件

`VideoPipelineEventsSnapshot` 包含：

- `id: UUID`：統計器識別；更換串流／編碼器物件時變更。
- `sampledAt: Double`：單調時鐘秒數。
- `events: [String: VideoPipelineEventValue]`：固定事件集合，僅包含已發生事件。每筆含 `count: UInt64` 及 `lastAt: Double`。
- `lastErrorCode: Int32?`：最後觀察到的 VT 失敗碼，保留歷史值，恢復成功不會清除。
- `filteredFrames: VideoFrameFilterSnapshot?`：被 useFrame 過濾的影格原因、最後一筆與連續長度；舊 JSON 為 nil。
- `idle(for:) -> Double?`：距離指定事件最後發生的秒數；從未發生回傳 nil。

### encoder 事件名稱

| 名稱 | 記錄時機 |
| --- | --- |
| encoderSubmitted | 呼叫 VTCompressionSessionEncodeFrame 前；不表示請求成功 |
| encoderCallback | 目前有效 session 收到 VT 回呼；包含失敗回呼 |
| encoderDelivered | 合法編碼影格被輸出 continuation 接受 |
| encoderKeyFrame | 關鍵幀被輸出 continuation 接受 |
| encoderDropped | 有效 session 的 VT 丟幀或回呼樣本無效／未就緒 |
| encoderFailure | 有效 session 記錄 VT 同步或非同步失敗碼 |
| encoderRecovery | append 捕捉錯誤，進入 session 重建流程；包含建立 session 失敗 |
| encoderFiltered | useFrame 篩選未接受影格；原因與 PTS 差見 `filteredFrames` |
| encoderUnavailable | 編碼器未運行，或 session／continuation 不可用 |
| encoderSessionChanged | session 屬性變更，包含重建、清除 |
| encoderKeyFrameSuppressed | 等待關鍵幀期間擋下非關鍵幀 |
| encoderYieldRejected | 輸出 continuation 未接受影格 |

事件是觀察次數，不一定等同唯一影格數：同步丟幀與回呼丟幀可能指向同一幀；失敗與重建也可以來自同一事件。不可把
所有事件相加當成丟幀總數。舊 session 作廢後的回呼不加入有效回呼／交付計數。

### 過濾原因（filteredFrames）

`filteredFrames.last` 保存最近一筆被過濾影格的 `reason`、`pts`、`lastAccepted`、`delta` 與 `uptime`；
`reasonCounts` 是固定理由的累計次數，`consecutive`／`maxConsecutive` 是目前與最長連續過濾數。
接受一筆影格只把 `consecutive` 歸零，不抹掉 `maxConsecutive`。

| reason | 條件 |
| --- | --- |
| beforeStart | 影格 PTS 早於本次啟動基準 |
| nonMonotonic | PTS 未大於最後一次被接受的影格（重複或倒退） |
| adaptiveThrottle | adaptiveFrameThrottle 的 dropRatio 未選中此影格 |
| frameInterval | frameInterval 幀率上限未達 |

`delta = pts - lastAccepted`：正值是被過濾後仍前進的內容時間，可看出「內容停了但時間軸前進」；
負值保留給 nonMonotonic。Delta 不是丟棄總量，也不能單獨證明掉幀原因。

### 編碼壓力（encoderPressure）

`encoderPressure` 把「我們送了多少、VT 回了多少、目前哪裡積壓」合成一個狀態；它只讀取既有事件與佇列快照，
不會觸發編碼或網路傳送。

| 欄位 | 意義 |
| --- | --- |
| state | `normal`、`queueBacklog`、`vtBacklog`、`callbackSlow`、`throttling`、`dropping`、`unavailable` |
| submitted / callbacks / delivered | 送入 VT／VT 回呼／下游接受的累計次數 |
| outstandingSubmissions | `submitted − callbacks`，只作趨勢；跨 session 重建可能被放大 |
| undeliveredCallbacks | `callbacks − delivered`，回呼但未被下游接受 |
| pendingFrames / highWatermark / lowWatermark | VT 目前 pending、判定高水位與解除低水位 |
| queued / oldestAgeSeconds / maxWaitSeconds | 編碼前原始影格佇列的目前深度與等待時間 |
| lastElapsedMilliseconds | 最近一筆 VT 提交到回呼的耗時 |
| lastHandoffWaitSeconds / lastReceivedToEncoderSeconds | mixer 交付到 queue、mixer 收到到送入 VT 的等待 |
| isBehind / shouldPauseRepeats | 是否處於任何壓力狀態；補幀機制應在此時暫停 |

狀態優先序：`dropping` → `vtBacklog` → `queueBacklog` → `callbackSlow` → `throttling` → `normal`。
高水位預設為 `max(2, ceil(expectedFrameRate / 12))`，若使用者設定 `maxFrameDelayCount` 則優先使用；
回呼耗時上限為 `max(50ms, 3 × 單幀時間)`。

限制：累計次數建立在事件追蹤器生命週期上，session 重建不會歸零；`outstandingSubmissions` 不是即時 VT 佇列深度，
請以 `pendingFrames`、`queued`、`oldestAgeSeconds` 判讀目前積壓。`unavailable` 代表沒有資料，不可當成零壓力。
壓力分類只依 VT 回呼、pending、編碼前佇列與最近 5 秒事件判定；它不代表 RTMP 網路已送出，也不能取代
`SocketBackpressure` 的待送位元組。

### output 事件名稱

| 名稱 | 記錄時機 |
| --- | --- |
| publishStarted / publishStopped | 推流工作開始／停止 |
| encodedReceived | RTMP append 收到壓縮影像 |
| outputUnavailable | 非推流狀態或出站佇列已關閉 |
| keyFrameSuppressed | RTMP 層等待關鍵幀而擋下非關鍵幀 |
| messageCreationFailed | 無法建立 RTMP 影像訊息 |
| videoQueued / videoQueueRejected | 影像訊息加入串流出站佇列成功／失敗 |
| connectionVideoAccepted / connectionVideoRejected | 視訊 chunk 訊息交給連線出站佇列成功／失敗；包含 sequence header，不等同影格數 |

連線入列成功不代表 socket 寫入完成、伺服器收到或解碼成功。世代失效時的舊 consumer 會退出，不一定再留下
accepted／rejected 事件，因此兩端差值不能直接當成排隊數。

事件、橋接層計數涵蓋所屬物件生命週期，跨推流重新開始持續累計；佇列計數則以各自 UUID 為範圍。主 App 若要顯示
每次推流的增量，需保存開始時快照；不可假設 publishStarted 後所有欄位歸零。

## 判讀限制

- ``VideoQueueSnapshot/received`` 包含輸入嘗試及拒收；consumed 是交付消費端。
- bytes／byteLimit 只涵蓋該佇列持有的估計資料量，不代表 App 記憶體。
- sampledAt、lastAt、Age、Wait、Idle 的原始單位是秒；文字摘要部分欄位轉成毫秒。
- lastPTS 是媒體時間，不能直接與取樣單調時間相減求延遲。
- 欄位為 nil、unavailable 或 ownerLockBusy 時顯示「未提供／本次未取得」，不要顯示成 0 或健康。
- 靜態畫面可能沒有新影格，單次 Idle 增加不代表卡住。應綜合來源是否持續輸入、PTS 是否前進、佇列等待及錯誤判斷。
- 子階段依序取樣，且生命週期不同；使用 queue.id／tracker id 判斷差值是否有效。橋接累計以串流實例為範圍，不能跨實例比較。
- 時間是單調時鐘，不是日期。UI 必須使用自己的接收時間判斷資料是否過期，不要跨程序直接相減。
- 內建日誌需要 RTMP／connection actor 可執行才會送出；actor 卡住時可能停止日誌。宿主定時呼叫 nonisolated 入口仍可觀察資料，但仍須依自己的傳送途徑交付。本版本不提供網路送達或伺服器解碼確認，也不自動根據診斷重啟編碼器。

## JSON 範例

以下為格式示意，UUID 與數值均為範例；可選 nil 欄位由 JSONEncoder 省略。

```json
{
  "schemaVersion": 4,
  "sampledAt": 120,
  "encoderInput": {"availability": "unavailable", "generation": 0, "missingDrops": 0},
  "bridgeReceived": 0,
  "pressureDrops": 0,
  "encoder": {
    "id": "00000000-0000-0000-0000-000000000001",
    "sampledAt": 120,
    "events": {}
  },
  "output": {
    "id": "00000000-0000-0000-0000-000000000002",
    "sampledAt": 120,
    "events": {"publishStarted": {"count": 1, "lastAt": 119}}
  }
}
```

## 接入與判讀

1. 更新至包含本 API 的底層版本。主 App 目前尚未自動更新套件鎖定版本。
2. 必要日誌轉送要保留 `event.always`：

   ```swift
   await connection.setOnLog { event in
       guard event.always || detailedLoggingEnabled else { return }
       // 將 event.message 與 event.detail 交給既有日誌處理器。
   }
   ```

3. 分析頁顯示各階段速率、等待時間及「距上次回呼／交付」；資料缺失標成未知。不要只用前段 FPS 顯示整體 healthy。
4. 原始輸入持續但 encoderCallback 不前進：查 VT 提交／回呼；callback 前進但 delivered 不動：查失敗與關鍵幀／
   yield 拒收；delivered 前進但 encodedReceived 不動：查編碼輸出 consumer；videoQueued 前進但
   connectionVideoAccepted 不動：查出站 consumer／連線。
5. 沒有輸入時，不應僅因 outputIdle 增加就報消費端故障。停止推流、背景暫停與資料未更新應分開呈現。

## 相關型別

- ``VideoPipelineEvent``
- ``VideoPipelineEventValue``
- ``VideoQueueStageSnapshot/Availability``
- ``VideoPipelineSnapshot``
- ``VideoMixerSnapshot``
- ``VideoQueueStageSnapshot``
- ``VideoQueueSnapshot``
- ``VideoQueueRates``
- ``VideoPipelineEventsSnapshot``
- ``VideoEncoderHealth``
- ``VideoEncoderPressureSnapshot``
- ``VideoEncoderTimingSample``
- ``VideoFrameCaptureTimeSource``

## 上游同幀交付追蹤

上游在來源回呼分配工作階段與單調遞增序號；加工時保留該識別，交付前建立
`VideoFrameTrace(session:sequence:sourcePTS:handedPTS:)`，透過
`MediaMixer.append(_:track:videoTrace:)` 交給底層。不要拿最新兩筆樣本猜測配對。
`sourcePTS` 填加工前的原始 PTS，`handedPTS` 填實際交付 buffer 的 PTS；
`handedUptime` 使用同程序 `ProcessInfo.processInfo.systemUptime`，不能填來源 PTS。

Mixer 入口記錄 receivedPTS／receivedUptime。VT 提交捕捉同一 buffer 的純數值 trace，
成功回呼保留於 VideoEncoderTimingSample；可核對 source → handed → received →
inputPTS → outputPTS，以及 handoffWaitSeconds、receivedToEncoderSeconds、elapsedMilliseconds。
附件未傳遞的離屏合成路徑會顯示 unknown，不拿另一張影格補上。這一版不追蹤 RTMP
接收端解碼，也不宣稱重複內容或感知同步已量測。丟棄幀仍以既有事件計數回報，
完整逐幀丟棄原因與離屏來源繼承另待接入。

`[VideoFrameAudit]` 每 30 秒最多一則，保留區間最慢編碼樣本與最多 8 筆週期歷史。
`[AudioTimelineAudit]` 以實際輸入／輸出樣本數計算秒數，報告來源跨度減輸入時長、
輸入減輸出時長、緩衝量及補零／丟棄計數。格式變更或來源大跳時另開世代並保留
重設前摘要；不跨世代拼接差值。這些差值可能含正常緩衝或缺口，不是自動補償值。
兩者沿用底層 info logger，不依賴 App 特定進階診斷開關；沒有新資料時不啟動 timer，
因此停流後沒有新的摘要不等於延遲歸零。

主 App 必須先更新套件版本再接入 trace 參數。未接入前編碼耗時仍可記錄，
上游交付識別為 unknown；請勿把只有底層通過 CI 標為端到端驗收完成。

## 無效來源 PTS 與幀間隔的入口診斷

`[SourceTimeAudit]` 觀測 MediaMixer 的 CMSampleBuffer 交付入口，分 audio／video 與
track 記錄 received、invalid、consecutiveInvalid、longestInvalidRun、recoveries。
firstBad／lastBad 保留原因（invalidCMTime、indefiniteCMTime、nonFinitePTS）、原始
CMTime value／timescale／flags／epoch 與入口 arrivalUptime；lastValidPTS 與到達時間分開。
此處 arrivalUptime 是底層 mixer 入口時間，不是擷取回呼時間；不能拿來替代來源 PTS。

有效 PTS 之間另記 lastDelta、minDelta／maxDelta、negativeDeltas、duplicateDeltas、
gapsOverHalfSecond（0.5–2s）、gapsOverTwoSeconds（≥2s），以及來源前進量與到達時間
前進量的 lastDrift／maxAbsDrift。負向與重複 PTS 分開計數，且不納入 min／max；無效
PTS 不中斷前一筆有效值，因此跨過無效區段的間隔會完整反映在 delta。

首次觀測、首次無效異常、首次間隔／漂移異常即回報（訊息帶 event=negativeDelta、
duplicateDelta、gapOver500ms、gapOver2s 或 arrivalDrift），其後異常最多每 30 秒
一則；正常入口也有低頻摘要。停止時另補摘要，避免節流期間的尾端異常或恢復消失。
每次 startRunning 重設診斷 session，無獨立 timer，只有固定計數及首末異常，不保留媒體。
此觀測涵蓋 CMSampleBuffer 入口，不涵蓋 AVCapture 內部輸入或 AVAudioBuffer／AVAudioTime
多載；也不能以沒有這類日誌推論所有來源時間正常。

間隔與漂移是入口量測，不代表內容同步或 mixer 輸出；`clockComparison=unverified`、
`contentSync=notMeasured` 的界線不變（內容同步改由下節 `ContentSyncAudit` 在有來源抓幀時間時量測）。漂移門檻 1 秒可能受主執行緒排程影響，需與
arrivalUptime 一起判讀，不能直接當成 A/V 偏移。

目前處置為 action=forwardedUnchanged、timestampFallback=none、downstreamAcceptance=unknown：
入口只觀測，維持既有交付行為；下游是否接受或丟棄不能從入口計數推定。需另外設計
拒收／推估策略，不能把觀測功能當成已修復無效時間。摘要使用既有 info logger，
主 App 更新套件後應在診斷匯出搜尋 SourceTimeAudit，驗證 info logger 確實留存。

## 音視訊配對與內容年齡（ContentSyncAudit）

`[ContentSyncAudit]` 以**到達時間**配對影音：只有 arrival 相差在 50ms 內才視為同一
時間窗，避免用「最新音訊 vs 最新影片」捏造 offset。每次 startRunning 重設 session；
停止時補一則摘要；正常每 30 秒最多一則，`contentOffset` 或 `ageSkew` 首次超過 1 秒時
立即回報 `event=contentLag`。

兩個階段分開累計：

- `stage=mixerInput`：MediaMixer 入口的**主視訊軌與主音訊軌**。這裡的 offset 會包含
  單軌延遲（例如 mic 的 80ms 緩衝），不是最終輸出。
- `stage=mixerOutput`：混音後真正送進 encoder 的影音。要判斷輸出 A/V，看這一個。

- `handedOffset`：兩軌實際交給 mixer／encoder 的 PTS 差（video − audio）。
- `contentOffset`：用媒體時間軸上的 `sourcePTS` 計算（video − audio）；
  它證明兩條軌對齊，**不代表畫面內容是新的**。
- `videoAge`／`audioAge`：`arrival − 抓幀時間`。`videoAge` 優先使用
  `VideoFrameTrace.captureHostTime`（真正的抓幀／顯示時間），沒有時才退回
  `sourcePTS`；`ageSkew = videoAge − audioAge`，正值代表影片內容比音訊舊。
- `slopePerMin`：最近最多 600 對樣本的線性斜率；可看出偏移是固定還是持續惡化。

摘要的 `captureTime` 有三種值：

| 值 | 意義 |
| --- | --- |
| `hostTime` | 有真正的抓幀時間；`videoAge`／`ageSkew` 可信 |
| `sourcePTS` | 只有媒體 PTS；可算 A/V 對齊，但**不能**據此宣稱內容同步 |
| `missing` | 沒有可用時間；必須視為警告，不是「同步正常」 |

`captureTimeSources{displayTime=…,presentationTime=…,handed=…,unknown=…}` 記錄每個來源
的樣本數；`captureHostTimeSamples` 是真正有 host time 的影片樣本數。

**要偵測「PTS 看起來正常、內容卻落後」**，上游必須在
`VideoFrameTrace(captureHostTime:captureTimeSource:)` 填入真正的抓幀時間。若 PTS 直到
編碼／交付時才產生，`videoAge` 會接近 0——這不是「同步正常」，而是「沒有可用的抓幀時間」。
`sourcePTS` 只作為媒體 PTS 與 A/V 配對，不可拿來冒充抓幀時間。輸出階段只有在 trace
附件沿著 mixer 傳遞時才會顯示 `captureTime=hostTime`；遺失時同樣是 missing／sourcePTS。
離屏合成或其他未攜帶 trace 的路徑亦然。

`MediaMixer.contentSyncDiagnostics()` 回傳入口摘要；
`MediaMixer.outputContentSyncDiagnostics()` 回傳混音輸出摘要。此審計只觀測，
不改 PTS/DTS，也不丟幀；`action=observeOnly`、`timestampChanged=none`、
`clockComparison=unverified`。
