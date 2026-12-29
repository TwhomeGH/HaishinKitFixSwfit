# TODO / 計畫

本文件追蹤尚未完成的實作、跨專案接入及驗收；`CHANGES.md` 記錄各次已完成的變更與當時驗證範圍。
實作完成不等於接入或驗收完成。部分完成時更新本項的剩餘工作；驗收完成後記錄證據，再移除或收斂待辦。

以下狀態核對於 2026-11-22，包含底層提交 `d75f53e3`。舊更新歷史中的「待 CI」是當時狀態，不據此推定所有舊項目至今都未通過。

## CI 狀態

- 2026-12-29｜分段診斷驗收：保留三個 Mac job。run `52539356966` 在第二套 iOS 失聯，前一套 simctl 取樣 10/12 逾時。待核對各階段獨立產物、健康檢查與無進度中止，並確認失敗後清理及重試不掩蓋原始結果。

狀態核對：2026-11-24。這節只記 CI 基礎設施狀態，不是功能驗收。

| Job | 狀態 | 證據 | 備註 |
|---|---|---|---|
| `RTCHaishinKit build + tests` | **PASS**（2026-11-24） | Swift Tests run `45310825713` | 空 SDP 重試、測試序列化與 v2 SwiftPM 快取都已生效 |

- 本輪八個 job 全綠：Foundation harness、RTMP macOS／iOS、RTC、HaishinKit macOS／iOS、TSan macOS／iOS。
- `netrc`、`swift build` 每次 10 分鐘上限＋重試仍保留；未來若在編譯前出現 SwiftPM dependency download／clone 失敗，job 會標 `INFRA-BLOCKED` 並保持紅燈，不把 infra 失敗顯示成綠燈。
- 2026-12-28 待遠端驗收：三個 Apple job。確認核心工作依序完成 RTMP 編譯、macOS 測試與兩套 iOS 測試，並在成功時保存 SwiftPM 快取。確認 RTC 在編譯成功後即使核心測試失敗仍可執行，TSan 僅在核心全綠後執行，兩平台有各自的產物。
- 比較整併前後的排隊、總耗時與快取命中。核心工作失敗時可能沒有新快取可還原。檢查分支保護是否仍要求舊 job 名稱。
- RTC 空 SDP 修正（`95defc1b`）已由 run `45310825713` 的 `rtc-tests` 成功驗證；`RTCPeerConnection` 不再回傳空 SDP。
- 其他 job（Foundation harness、RTMP macOS／iOS、HaishinKit macOS／iOS／TSan）不受此項影響；A1–A6 不因 RTC infra 失敗而停等。

## 二進位依賴盤點後續

- [ ] **SRT／RTC 依賴修正適用性與封裝來源**：第一輪盤點與第二輪升級路徑核對見 [二進位依賴盤點](./BINARY_DEPENDENCY_AUDIT.md)。libdatachannel v0.24.7／libsrt v1.5.7 已改為共享 OpenSSL-Package，必須成對升級；尚未升級，不能以下載／checksum 通過當作安全或可用性驗收。
- [ ] **SRT／RTC 獨立驗收**：已補 RTC 的 macOS 建置與 C API 生命週期測試基線（`rtc-tests`）；連線／重連、多實例停止釋放、SRT 平台編譯與連結仍未驗收。核心／RTMP 測試與 OutgoingStream TSan 不代表這兩模組已通過。

## 待實作／設計

- [ ] **內容延遲量測契約（與 ReplyKit 共同）**：`VideoFrameTrace.sourcePTS` 目前仍是交付 PTS，`AVContentSyncAudit` 的 `contentOffset`／`ageSkew` 因此可能接近 0，卻量不到真正的內容落後。需要由擷取端提供真正的抓幀／顯示時間（A1），再以內容年齡做有界丟棄（A2）與 flush 事件（A3）；詳細待辦與驗收見 ReplyKit `TODO.md` 的「內容延遲與錄影驗收（FixVideoTools 觀察）」。

- [ ] **共同起播原點與有界起播協調**：目前影音仍各自以首筆歸零。先確認來源時鐘契約，再設計首包等待上限、單軌發布、後加入軌道及重連重設；不能依編碼回呼先後推算偏移。驗收需確認原始起始偏移被保留，缺少其中一軌時也不無限等待。見 [影音時間戳對齊策略](./AV_TIMESTAMP_ALIGNMENT.md)。
- [ ] **離屏合成來源追蹤與重複畫面標記**：目前同幀附件可由 mixer 交付一路供 VT 觀測；離屏合成尚未保留完整來源關聯。定義合成影格所用來源序號、來源 PTS、重用或無新畫面的原因；多來源合成不可假裝只有一個來源。無資料時維持未知。
- [ ] **同幀識別延伸到 RTMP 與丟棄原因**：目前 VT 同幀觀測與 RTMP 入列嘗試序號尚未串成同一識別。補齊跨階段關聯及受限容量的丟棄摘要，涵蓋佇列滿、節流、等待 keyframe、舊世代及停止；成功入列不當作遠端收到或解碼成功。
- [ ] **音訊重採樣前後逐批關聯**：已有 AudioTimelineAudit 累計時長、世代、補零與丟棄計數；尚無逐批來源到輸出對照。設計能表達一批拆多批／多批合一批的有界關聯，並補 AAC AudioCodec 轉換器摘要；不能假設每個 buffer 都是單一 1024-sample packet。
- [ ] **對端 ACK 進展診斷**：RTMPTransportDiagnostics.acknowledgedBytes 目前仍為 nil。補接 ACK 累計、最近進展及重連／計數回繞處理；明確區分本機 socket completion、對端 ACK 與伺服器解碼，無 ACK 不能顯示為零或直接認定斷流。

## 跨專案接入：ReplyKit 主 App

- [ ] **更新底層套件並傳入來源識別**：本批 Apple CI 通過後更新主 App 套件鎖定。在來源回呼建立 session／sequence，經加工保留原始 PTS，交付時傳入 VideoFrameTrace；核對 source、handed、received、VT input／output 為同一幀。未支援路徑顯示 unknown，不以兩筆最新值配對。
- [ ] **確認低頻摘要進入診斷匯出**：檢查 VideoFrameAudit／AudioTimelineAudit 能經既有 logger 留存與匯出；關閉進階診斷也可取得基本摘要。沒有新資料時不產生摘要，不能解讀為延遲歸零。

## 已實作，待驗收

- 首幀啟動：在 Apple SDK 驗證 48 kHz 雙聲道 AAC-LC 標頭測試。實機核對兩條來源的 PublishStartup、VideoCodec 與 Socket 日誌，確認首次與續播的音訊標頭先於 raw、視訊配置先於首張關鍵幀。分清同步接受和實際編碼成功。

- RTMP 首次發布回復：在 Apple SDK 執行 `RTMPStreamPublishTests`，確認取消建立串流後能處理遲到回覆，舊世代無法重啟新發布的 Codec。以測試服務驗證首次拒絕、無回覆後停止、同一連線重新發布、已成功後斷線續播，核對 Codec 啟停、舊 stream 的 deleteStream 與首筆影音送達。Windows 模擬未涵蓋真實傳輸或硬體編碼。


- [ ] **本批 Apple SDK 編譯與 Swift Testing**：驗證 d75f53e3 的附件讀寫、同幀配對、舊 session 作廢、舊 JSON 解碼、音訊缺口與重設。已通過 Windows Swift 語法檢查、純數值 10 萬區塊驗證及差異檢查；這些不替代 Apple 平台測試。
- [ ] **長時間影音內容同步**：來源端同步事件或原始畫面時鐘，對照未轉碼接收檔及最終回放；涵蓋不同時起播、靜態畫面、來源停頓恢復及重連。保存同幀各階段 PTS／等待、音訊樣本跨度與內容對位證據，確認偏差從哪一層開始。時間戳遞增或沒有 warn 不代表內容同步通過。
- [ ] **診斷資源與生命周期**：長時間運作及反覆重建時，確認歷史最多 8 筆、摘要最多每 30 秒一次、無額外影格／PCM 持有、舊世代不污染新觀測；停止後不另起 timer。記錄實機日誌量與資源觀察結果。

## 已完成的基礎

同幀交付 API、VT 同次提交／回呼觀測、低頻有界摘要及音訊累計稽核已實作，詳見 [更新歷史](../CHANGES.md) 的「2026.11.22 同幀交付與音軌樣本時間稽核」。目前未證明它們已修復回放的數秒畫面落後。
