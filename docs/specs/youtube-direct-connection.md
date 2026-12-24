# YouTube 下載直接連線（`youtube-direct-connection`）

## Purpose

系統 DNS 把 YouTube 導到國外代理 IP 時（例如用 NextDNS 擋廣告），讓 yt-dlp 改連 YouTube 的真實 IP，而不影響系統 DNS、瀏覽器與其他 App。名詞定義見[術語表](../design/glossary.md)。

## Requirements

### Requirement: 設定開關

設定頁「下載」區塊 SHALL 提供「YouTube 下載直接連線」開關，預設關閉。關閉時系統 MUST NOT 啟動直連 proxy、發出 DoH 查詢、改變 yt-dlp 的環境變數，或寫入直接連線的日誌。

系統 SHALL 在每次啟動 yt-dlp process 前讀取開關並決定路徑，該 process 期間不變。

#### Scenario: 開關關閉

- **WHEN** 開關關閉且系統為 YouTube 網址啟動 yt-dlp
- **THEN** yt-dlp 收到的環境變數與引數 SHALL 和沒有這個功能時相同

#### Scenario: 下載途中關閉開關

- **GIVEN** 一個下載正經由直連 proxy 傳輸
- **WHEN** 使用者關閉開關
- **THEN** 該傳輸 SHALL 繼續到完成
- **AND** 之後啟動的 process SHALL 走原路徑

### Requirement: 適用範圍

開關開啟且網址的主機名稱是 `youtube.com`、`youtu.be`、`youtube-nocookie.com` 或它們的子網域時適用，不分大小寫，也不看路徑。影片資訊、播放清單、媒體選項與下載的每一次 yt-dlp process 都 SHALL 適用，包含重試與帶 cookies 的那一次。使用哪個下載指令 SHALL 維持 [multi-site-download](multi-site-download.md) 的規則。

縮圖與首播影片的網頁標題查詢不經由 yt-dlp，不適用。

#### Scenario: YouTube 網域

- **WHEN** 網址是 `https://www.youtube.com/live/abc`、`https://youtu.be/abc` 或 `https://WWW.YOUTUBE.COM/watch?v=abc`
- **THEN** 系統 SHALL 提供直接連線

#### Scenario: 其他網站

- **WHEN** 網址是 `https://x.com/a`、`https://notyoutube.com/watch?v=1` 或 `https://example.com/?u=youtube.com`
- **THEN** 系統 MUST NOT 發出 DoH 查詢或加入環境變數

#### Scenario: 帶 cookies 的第二次查詢

- **GIVEN** 不帶 cookies 的查詢因需登入而失敗
- **WHEN** 系統帶 cookies 重試
- **THEN** 第二次 process SHALL 同樣收到直接連線的環境變數

### Requirement: 以環境變數提供

提供直接連線時，系統 SHALL 為 yt-dlp 設定 `https_proxy` 與 `http_proxy` 為 `http://127.0.0.1:<埠>`、`no_proxy` 為 `localhost,127.0.0.1,::1`，並覆蓋 App 繼承到的同名變數。需要 `http_proxy` 的原因：yt-dlp 交給 ffmpeg 的下載只讀這個變數。

使用者下載指令中的 `--proxy` 優先於環境變數，因此只影響下載，不影響查詢。

#### Scenario: 下載經由直連 proxy

- **GIVEN** 開關開啟且事前檢查成功
- **WHEN** 系統啟動下載
- **THEN** yt-dlp SHALL 收到上述三個環境變數，並能經由該埠取得內容

### Requirement: 事前檢查與退回原路徑

提供直接連線前，系統 SHALL 先以 DoH 查詢 `www.youtube.com` 的 A 紀錄，上限 3 秒。查詢失敗、逾時或沒有 A 紀錄時，這次 process SHALL 走原路徑，並從失敗起記住 60 秒；期間內啟動的 process SHALL 直接走原路徑，不再查詢。失敗記憶只存在記憶體。

直連 proxy 3 秒內無法開始監聽時，這次 process SHALL 走原路徑，下次 SHALL 重新嘗試，不套用 60 秒的失敗記憶。

系統 MUST NOT 在 yt-dlp 執行途中切換路徑；真實 IP 查得到但連不上時，該次 process 直接失敗。

#### Scenario: 事前檢查失敗

- **GIVEN** 開關開啟，但 DoH 查詢失敗
- **WHEN** 系統啟動下載
- **THEN** yt-dlp 收到的環境變數與引數 SHALL 和開關關閉時相同

#### Scenario: 失敗記憶過期

- **GIVEN** 事前檢查在 60 秒前失敗，之後 DoH 恢復正常
- **WHEN** 系統再次啟動 yt-dlp
- **THEN** 系統 SHALL 重新查詢並提供直接連線

### Requirement: 直連 proxy

直連 proxy SHALL 只監聽 `127.0.0.1`，使用系統分配的埠；第一次需要時啟動，之後沿用到 App 結束，失效時重新啟動。它只接受 HTTP `CONNECT`，其他請求 SHALL 直接關閉，不建立對外連線。它不限制目標網域，因為 yt-dlp 會連到 YouTube 以外的輔助網域。

每個 `CONNECT` 的主機名稱 SHALL 以 `https://1.1.1.1/dns-query` 查 A 紀錄（上限 3 秒），再依序嘗試最多 3 個 IP（每個上限 3 秒）。查不到、全部連不上，或目標直接寫 IP 時 SHALL 回應 `502`，MUST NOT 改用系統 DNS。DoH 與對外連線 MUST NOT 經過 macOS 的系統 proxy。只支援 IPv4。

任一端關閉或出錯時，兩端 SHALL 都關閉。回應 `200` 之後 MUST NOT 再寫入上游內容以外的資料。

有連線經過時，系統 SHALL 以 `beginActivity` 避免 App Nap 節流，全部結束後釋放。

#### Scenario: 名稱只有 DoH 查得到

- **GIVEN** 主機名稱在系統 DNS 查不到，但 DoH 查得到
- **WHEN** yt-dlp 經由直連 proxy 連線
- **THEN** 連線 SHALL 成功

#### Scenario: 非 CONNECT 請求

- **WHEN** 直連 proxy 收到 `GET http://example.com/`
- **THEN** 連線 SHALL 關閉，且沒有 DoH 查詢或對外連線

#### Scenario: 傳輸途中一端中斷

- **WHEN** yt-dlp 被終止，或上游重設連線
- **THEN** 另一端的連線 SHALL 一併關閉

### Requirement: 事前檢查期間取消

下載在事前檢查期間被取消時，系統 MUST NOT 啟動 yt-dlp process。任務狀態的處理見 [download-reliability](download-reliability.md)「取消不呈現為失敗」。查詢影片資訊等 process 不會中途取消。

#### Scenario: 等待 DoH 時取消下載

- **GIVEN** 下載正在等待事前檢查
- **WHEN** 使用者取消、暫停或移除任務
- **THEN** 下載 SHALL 以 `YTDLPError.cancelled` 結束，且沒有啟動 yt-dlp process

### Requirement: 日誌

開關開啟時，系統 SHALL 在每次啟動 YouTube 的 yt-dlp process 前，於檔案日誌記錄「提供直接連線」，或「走原路徑」與原因（查詢失敗、先前查詢曾失敗、直連 proxy 無法啟動）。寫「提供」是因為使用者的 `--proxy` 可能覆蓋它。

#### Scenario: 退回原路徑的原因

- **WHEN** 事前檢查失敗
- **THEN** 日誌 SHALL 包含「走原路徑」、原因與網址

證據邊界：日常測試以注入的解析結果、本機上游與假的 yt-dlp 驗證，不能證明真實 DoH、真實 yt-dlp 與 ffmpeg 的行為；「不使用系統 proxy」與 `beginActivity` 沒有離線測試。

## 來源 change

- 2026-12-24-youtube-direct-connection（[設計](../design/2026-12-24-youtube-direct-connection.md)、[任務](../task/2026-12-24-youtube-direct-connection.md)）

## 對應程式碼

- `Tubify/Services/YouTubeDirectConnection.swift`
- `Tubify/Services/YTDLPService.swift`
- `Tubify/Services/YouTubeMetadataService.swift`
- `Tubify/Models/AppSettings.swift`
- `Tubify/Views/SettingsView.swift`
- `TubifyTests/YouTubeDirectConnectionTests.swift`
- `TubifyTests/YouTubeMetadataServiceTests.swift`
