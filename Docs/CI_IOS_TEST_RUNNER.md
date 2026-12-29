# iOS 測試 Runner 啟動與故障處理

## 工作與階段

Swift Tests 保留三個 Mac job。核心 Mac 先編譯 RTMP，再依序執行 macOS、RTMP iOS 和 HaishinKit iOS 測試。RTMP 套件測試失敗時，後一套仍可獨立檢查環境。RTC 在核心編譯成功後具備執行資格，TSan 需核心工作成功。Linux 驗證獨立執行。

四套 iOS 測試使用 `.github/scripts/run_ios_tests.py`。首次執行的各階段直接列於 Actions 頁面。每套測試沿用同一個 Runner、專用模擬器和 DerivedData。模擬器 runtime 取自 IOS_TEST_RUNTIME（27.0），找不到就失敗。TSan iOS 也使用這個版本，保留 OutgoingStreamTests 篩選和 Thread Sanitizer。

| 階段 | 主要工作 | 命令時限 | Step 上限（含上傳） |
|---|---|---|---|
| Simulator | 選擇可用 iPhone，建立、開機並等待就緒 | create 90 秒、boot 120 秒、bootstatus 300 秒 | 14 分鐘 |
| Build | 確認專用 UDID 已開機，再 build-for-testing | 25 分鐘 | 30 分鐘 |
| Test | 再次確認相同 UDID，再 test-without-building | 11 分鐘 | 16 分鐘 |
| Finish | 清理專用模擬器、彙整結果，必要時重試 | shutdown、delete 各 60 秒 | 含一次重試最多 42 分鐘 |

Step 時限是保護上限。各 job 原有總時限仍優先適用。不要加總當作預期執行時間。手動執行完整流程可用 `python3 .github/scripts/run_ios_tests.py RTMPHaishinKitTests .build/manual-rtmp`，再次執行請用新的輸出目錄。分段執行依序傳入 `--phase simulator`、`build`、`test`、`cleanup`，共用相同 target 和輸出目錄。每次嘗試的 state.json 傳遞 UDID、建置路徑與退出碼，缺少前置成功紀錄時拒絕往下執行。

## 健康檢查與無進度偵測

- 每次 Simulator、Build、Test 開始前限時查詢 CoreSimulator，兩次各 20 秒，中間等待 3 秒。服務無回應、JSON 不可用或目標裝置未開機時停止該套後續工作。
- xcodebuild 每 30 秒回報檔案增量、安靜秒數及最近進度。每約 60 秒記錄 CPU、磁碟、記憶體壓力、Swap、工具程序彙總與目標裝置狀態。無法取得的數值保持未知。RSS 加總可能重複計算共享頁面。
- 連續 180 秒無新輸出先警告。連續 300 秒無輸出，且最近連續三次 simctl 不健康、樣本間隔至多 120 秒、末次距今至多 90 秒，才提早終止該命令程序群並回傳 124。這是疑似停滯，不能據此證實死鎖。只有沉默或單次探測逾時不會提早終止。
- 原始退出碼由 Finish 判定。僅開機故障或明確的 XCTest 連線前卡住，且專用裝置清理成功時，允許建立新模擬器重試一次。已有成功建置便重用。編譯錯誤、斷言失敗、建置或測試逾時與預檢失敗均不重跑。只清理本次 UDID，不重啟整個服務。

## 取得證據

每個階段結束即嘗試上傳 `<target>-<phase>-<run_attempt>-<attempt>`，含階段日誌、狀態、destination.txt、runner-health.log 和 watchdog.log（若已產生）。Test 先上傳，再清理。上傳失敗不覆蓋測試結果。若 Runner 中途失聯，僅已完成上傳的階段有保障。查不到 Test 產物不能直接判定測試斷言失敗。

完整產物另保留 attempt-1、attempt-2、各階段 xcresult（若已產生）、最後一次 ios-tests.log、exit-code、attempts.md 與失敗摘要。重試時首次編譯日誌在 attempt-1。

## 驗證

執行 `python3 -B -m unittest discover -s .github/scripts -p 'test*.py'`。遠端驗收需確認真實 CoreSimulator 裝置、分段上傳、失敗回報與 TSan 篩選。

## 編譯錯誤摘要

`ci_test_summary.py` 從完整 log 提取並去重檔名、行號與原因，先移除 ANSI 顏色。Swift driver 附加的長命令不塞入錯誤清單，完整內容仍留在原始 log。只有 Build failed 而沒有來源位置時，明確標示無法定位，不能猜測檔案。macOS build artifact 同時保留原始 log 與 ci-summary.md。
