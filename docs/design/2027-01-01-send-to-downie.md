# send-to-downie 計畫

> 日期：2027-01-01　任務文件：[../task/2027-01-01-send-to-downie.md](../task/2027-01-01-send-to-downie.md)　術語：[glossary.md](glossary.md)　規格：[multi-site-download](../specs/multi-site-download.md)（T1 補上）

## 1. 要解決的問題與成功條件

Tubify 接受任何 `http`／`https` 網址，但有些網頁 yt-dlp 不支援。例如 `https://ethanhuang13.plus/foreground-session-21-what-it-means-to-be-good-at-ai/` 會以 `Unsupported URL` 失敗，而 Downie 4 抓得到。現在只能複製連結、切到 Downie 再貼上。

**成功條件**：非 YouTube 網域的任務失敗後，在右鍵選單按「送到 Downie」，Downie 4 就會收到該任務的原連結。

### 現況（看程式碼確認）

- 格式正確的網址都能加入佇列，只接受 `http://`、`https://` 開頭（`Tubify/ViewModels/DownloadManager.swift:402`、`:1349`）。收連結的部分不用改。
- 右鍵選單在 `Tubify/Views/DownloadItemView.swift:174`，所有狀態都有「複製連結」「在瀏覽器中打開」。
- YouTube 網域的判斷已存在，是 private：`YouTubeDirectConnection.isYouTubeHost`（`Tubify/Services/YouTubeDirectConnection.swift:82`）。
- App 沒有啟用 sandbox（`Tubify/Tubify.entitlements`），可以開啟其他 App。

## 2. 不做清單

| 項目 | 原因 |
| ---- | ---- |
| 失敗後自動送到 Downie | 使用者要的是手動按鈕。 |
| 解析網頁找出影片或 `.m3u8` 網址 | 送原連結即可，由 Downie 解析（探針已確認）。 |
| 送出後移除任務或標成完成 | 使用者決定保留：Tubify 不知道 Downie 有沒有下載成功。 |
| 設定開關、自選其他下載器 | 沒有安裝 Downie 4 就不顯示，不需要設定。 |
| 支援 Downie 3 或其他 bundle ID 的版本 | 使用者用的是 Downie 4。 |
| 失敗以外的狀態（含已取消、直播處理中） | 使用者指定失敗後才顯示。 |
| 傳送 cookies、自訂名稱或下載資料夾 | 需求只有送連結。 |

## 3. 行為規則

- **R1 顯示條件**：以下全部成立才顯示「送到 Downie」，否則選單沒有這一項：任務狀態是 `failed`；網址解析得出 host，而且 host 不屬於 YouTube 網域；macOS 找得到 Downie 4。`youtube.com/live/`、頻道網址雖然用通用指令下載，仍屬於 YouTube 網域，不顯示。這裡用的是 YouTube 網域，不是 `multi-site-download` 規格分流指令用的 YouTube URL。
- **R2 位置**：排在「在瀏覽器中打開」之後。
- **R3 送出**：把 `task.url` 交給 Downie 4，不經過預設瀏覽器。網址不允許的字元（例如中文）做百分比編碼，既有的 `%XX` 不得再次編碼；本來就合法的網址一字不變。已知限制：含不合法字元的網址若另有 `%25` 後接兩個十六進位字元（例如 `影?u=x%252Fy`），`%25` 可能被還原成 `%`，因為極少見，不處理。任務的狀態、錯誤訊息與清單位置都不變，可以重試或再送一次。
- **R4 送出失敗**：顯示標題為「無法送到 Downie」的提示，並由 `send` 寫入系統 log。內容：找不到 App 時是「找不到 Downie 4。」，macOS 回報錯誤時是該錯誤的 `localizedDescription`。任務不變。成功時不另外提示，因為 Downie 會跳到前景。

## 4. 模組與介面變更

### 新增 `DownieHandoff`（`Tubify/Services/DownieHandoff.swift`，`@MainActor`）

藏住 Downie 4 的 bundle ID、安裝偵測、顯示條件與 `NSWorkspace` 的開啟方式。View 只問能不能送，以及送出。

```swift
// 呼叫端（DownloadItemView）
if DownieHandoff.live.canSend(task) { Button("送到 Downie") { /* Task { try await DownieHandoff.live.send(task) }，catch 後顯示提示 */ } }

// 介面
func canSend(_ task: DownloadTask) -> Bool          // R1
func send(_ task: DownloadTask) async throws        // R3；錯誤的 localizedDescription 就是 R4 的內容
init(locateApp: @escaping () -> URL?, open: @escaping (_ link: URL, _ app: URL) async throws -> Void)
static let live: DownieHandoff                      // 正式實作
```

`canSend` 先檢查狀態與網域，最後才查安裝狀態。`send` 轉換網址時不能只用 `URL(string:)`，它會把 E9 (a) 的 `%2F` 變成 `%252F`；§6 有已驗證可行的做法。

### 修改

- `YouTubeDirectConnection.isYouTubeHost(_:)` 由 private 改為 internal，網域清單維持一份。
- `DownloadItemView` 的對外介面不變，直接使用 `DownieHandoff.live`。

### 落選方案

- **由 `DownloadManager` 提供方法、`ContentView` 用 closure 傳入**：這件事不改佇列也不改任務，卻要多改 `DownloadManager`、`ContentView` 與每個 Preview。
- **用 `downie://` URL scheme**：連結要另外編碼，還依賴 Downie 的私有格式；直接以 App 開啟連結已由探針確認可行。

取捨：接受 View 直接使用一個 service（`PermissionService` 已有先例），換取不擴大 `DownloadManager`。

### 受影響的消費者

- `isYouTubeHost` 目前唯一的呼叫端是 `processEnvironment(for:)`，行為不變。
- 持久化格式、設定、URL Scheme 與 Whispify callback 都不變。重啟後還原的失敗任務同樣適用 R1。
- Xcode 專案逐檔列出來源，新檔要加進 `Tubify.xcodeproj`。

## 5. 驗收範例

「已安裝」指 `locateApp` 回傳路徑。

| 編號 | 前提 | 操作 | 預期結果 | 規則 |
| ---- | ---- | ---- | ---- | ---- |
| E1 | 已安裝；§1 的範例連結，任務失敗 | 開右鍵選單，按「送到 Downie」 | Downie 4 收到完全相同的連結；任務仍是失敗，錯誤訊息不變 | R1–R3 |
| E2 | 已安裝；`https://cdn.example.com/a/index.m3u8?token=x%2Fy&u=x%252Fy`，任務失敗 | 同 E1 | 送出的連結一字不變，`%2F` 與 `%252F` 都沒有被改寫 | R3 |
| E3 | 已安裝；失敗任務的網址為 `https://www.youtube.com/watch?v=dQw4w9WgXcQ`、`https://youtu.be/dQw4w9WgXcQ`、`https://www.youtube.com/live/abc` 或 `https://m.youtube.com/@name` | 開右鍵選單 | 都沒有「送到 Downie」 | R1 |
| E4 | 已安裝；`https://example.com/?u=youtu.be/abc`，任務失敗 | 開右鍵選單 | 有「送到 Downie」，因為 host 不是 YouTube | R1 |
| E5 | 已安裝；非 YouTube 網域的任務處於 `failed` 以外的任一狀態 | 開右鍵選單 | 沒有「送到 Downie」 | R1 |
| E6 | 未安裝；非 YouTube 網域的任務失敗 | 開右鍵選單 | 沒有「送到 Downie」 | R1 |
| E7 | 選單顯示後 Downie 4 才被刪除，或 macOS 回報開啟失敗 | 按「送到 Downie」 | 顯示「無法送到 Downie」與 R4 的對應內容；任務不變 | R4 |
| E8 | 已安裝但沒有執行；§1 的範例連結，任務失敗 | 按「送到 Downie」 | Downie 4 啟動並收到連結（尚未驗證，見 §6） | R3 |
| E9 | 已安裝；失敗任務的網址為 (a) `https://example.com/?q=影片&t=x%2Fy`、(b) `https://example.com/[1080p]影片.mp4?t=x%2Fy` | 同 E1 | 送出 (a) `https://example.com/?q=%E5%BD%B1%E7%89%87&t=x%2Fy`、(b) `https://example.com/%5B1080p%5D%E5%BD%B1%E7%89%87.mp4?t=x%2Fy` | R3 |
| E10 | 已安裝；網址為 `https://`（解析不出 host），任務失敗 | 開右鍵選單 | 沒有「送到 Downie」 | R1 |

## 6. 探針結果與待驗證

2027-01-01 在 macOS 27.3.1、Downie 4.13.10 上執行：

| 問題 | 做法 | 結果 |
| ---- | ---- | ---- |
| 範例連結為何失敗 | `yt-dlp --simulate -f 'bv*+ba/b' <範例連結>`（2026.12.12，沒帶 cookies） | `ERROR: Unsupported URL` |
| 能否偵測 Downie 4 | `NSWorkspace.urlForApplication(withBundleIdentifier: "com.charliemonroe.Downie-4")` | 回傳 `/Applications/Downie 4.app`；不存在的 ID 回傳 nil |
| Downie 是否接收一般連結 | `NSWorkspace.open([連結], withApplicationAt:configuration:)` 送出範例連結，當時 Downie 已在執行 | 沒有錯誤；使用者確認 Downie 收到並抓到影片 |
| 偵測會不會拖慢清單 | 連續查詢 200 次 | 首次 5.7 ms，中位數 0.003 ms |
| 怎麼轉成 `URL` 才符合 R3 | 合法網址（`URL(string:encodingInvalidCharacters: false)` 不是 nil）直接用，否則以 `URL(string:)` 轉換後，把 `%25XX` 還原成 `%XX`；共試 10 個網址 | 9 個正確，包含 E2、E9、`a[]=1`、`100%` 與中文網域（變成 punycode）；唯一不對的是 R3 的已知限制 |

待驗證（E8）：Downie 4 尚未執行時送出連結。探針沒有關閉使用者的 Downie，由 T1 的手動驗收確認。若 Downie 只啟動而沒收到連結，T1 維持未完成，先回報使用者再決定做法；`DownieHandoff` 的介面不受影響。

## 7. 實作順序

只有 T1，沒有前置工作。見[任務文件](../task/2027-01-01-send-to-downie.md)。

## 決策紀錄

- 使用者決定：送出後保留任務；沒安裝 Downie 4 就不顯示；YouTube 網域一律不顯示；送出失敗時跳出提示；實機由使用者手動驗收。
- 由規劃者決定：只在 `failed` 顯示（依需求字面）、選單位置、提示標題、成功時不提示。
