# youtube-direct-connection 計畫

> 日期：2026-12-24　任務文件：[../task/2026-12-24-youtube-direct-connection.md](../task/2026-12-24-youtube-direct-connection.md)　術語表：[glossary.md](glossary.md)　規格：`docs/specs/youtube-direct-connection.md`（T2 新增）

## 1. 要解決的問題與成功條件

使用者的 Mac 透過 Tailscale 使用 NextDNS。NextDNS 會把 YouTube 相關網域解析到國外的代理 IP，瀏覽器因此沒有廣告；但 yt-dlp 也走同一條路，結果連到代理 IP 要約 0.31 秒（真實 IP 約 0.004 秒；實際驗證，沒有留存輸出），不帶 cookies 時還會被 YouTube 要求確認不是機器人。下載不會播放廣告，繞去國外沒有好處。

**成功條件**：在設定打開「YouTube 下載直接連線」後，Tubify 查詢與下載 YouTube 影片時直接連到 YouTube 的真實 IP；系統 DNS、瀏覽器與其他 App 完全不受影響。開關預設關閉，關閉時行為和現在相同。

### 實際情境

- 前提：系統 DNS 是 NextDNS，`www.youtube.com` 解析到 `209.23.46.2`、`87.120.102.2`、`199.244.183.211`（國外代理）。
- 操作：把 `https://www.youtube.com/watch?v=aqz-KE-bpKQ` 加入 Tubify。
- 目前：yt-dlp 連到國外代理，YouTube 判定國家為 US（實際驗證，沒有留存輸出）。
- 期望：yt-dlp 經由直連 proxy 連到真實 IP，影片伺服器是台灣的節點。

### 現況

以下除另外標明外，都是看程式碼確認：

- yt-dlp 由兩個 actor 啟動。下載在 `YTDLPService.executeDownload`（`Tubify/Services/YTDLPService.swift:919`，環境變數在 `:994-1004`）；元資料在 `YouTubeMetadataService.runYTDLPProcess`（`Tubify/Services/YouTubeMetadataService.swift:557`），由 `fetchVideoInfo`、`fetchPlaylistInfo`、`fetchMediaOptions` 呼叫。
- 下載指令的分流由 `DownloadManager.isValidYouTubeURL`（`Tubify/ViewModels/DownloadManager.swift:1350`）判斷，只認 `watch`、`youtu.be`、`playlist`、`shorts`；`/live/`、`/embed/` 與頻道網址使用通用指令。
- 元資料查詢使用固定引數，不讀使用者的下載指令，所以指令裡的 `--proxy` 現在就不影響查詢（`YouTubeMetadataService.swift:225-275`、`:474-516`）。
- 取消或移除任務時，只有狀態為 `.downloading` 才會通知 service（`DownloadManager.swift:1188-1202`）。查詢中的 yt-dlp process 現在就不會被中止。
- 下載流程收到錯誤時，只有狀態是 `.paused` 或 `.cancelled` 才不改成失敗（`DownloadManager.swift:1139`）。在舊流程結束前「暫停後立即恢復」（狀態變成 `.pending`）或移除任務（狀態仍是 `.downloading`），會被標成失敗或送出失敗通知。現在這段時間很短，R4 的事前檢查會把它拉長到最多 3 秒（第一次啟動 proxy 時，R5 可能再加 3 秒）。
- 播放清單逐支依序查詢媒體選項（`DownloadManager.swift:752-758`）。
- 兩個 service 以 `init(ytdlpPathProvider:)` 建立測試實例，正式程式用 `shared`。
- App 沒有啟用 sandbox（`project.yml` 的 `ENABLE_APP_SANDBOX: NO`）。
- Tailscale 沒有使用 exit node，封包從本機網路直接出去；只有 DNS 答案不同（實際驗證，`tailscale debug prefs`、`dig`、`route`）。

## 2. 不做清單

| 項目 | 原因 |
| ---- | ---- |
| 修改系統 DNS、Tailscale 或 NextDNS 設定 | 瀏覽器會一起失去擋廣告的效果。 |
| 自動偵測 DNS 是否被改寫後自動開啟 | 手動開關就能解決問題；偵測還要處理誤判。 |
| 讓使用者選擇 DNS 服務 | Cloudflare 一個就夠。固定網址少一個設定與驗證。 |
| 套用到非 YouTube 網站 | 問題只發生在 YouTube，其他網站維持原樣。 |
| 縮圖（`AsyncImage`）與 `fetchTitleFromWebpage` 走直接連線 | 縮圖網域沒有被改寫（實際驗證）；網頁標題只是首播查詢失敗時的退路，現在的路徑可以用。 |
| 下載途中切換路徑 | 影片網址綁定查詢時的 IP，同一個 process 混用兩條路徑可能被拒絕。每次啟動 yt-dlp 時決定一次。 |
| 因為地區限制失敗時自動改走原路徑 | 需要可靠分辨錯誤訊息；使用者關掉開關再重試即可。 |
| 真實 IP 查得到但連不上時改走原路徑 | 少見。直接失敗，使用者可關掉開關。 |
| IPv6 | 只查 A 紀錄。同一個 process 混用 IPv4 與 IPv6 時，出口 IP 會不一致。純 IPv6 網路查得到 A 紀錄但連不上，這時要關掉開關。 |
| 快取查到的 IP | DoH 查詢實測 6～49 毫秒，每支影片只有幾次連線。沒有快取就沒有過期問題。只記住「查不到」（R4）。 |
| 改變下載指令的分流規則 | 直接連線以網域判斷，和使用哪個下載指令無關。 |
| 查詢時套用下載指令裡的 `--proxy` | 現在就不套用，使用者已確認維持。 |
| 讓查詢中的 yt-dlp 可以取消 | 既有行為，和這次的問題無關。 |
| 轉送一般的 `http://` 請求 | 使用者貼上 `http://` 的播放清單或頻道網址時，yt-dlp 會先送一次 `http://` 請求，失敗後改用 HTTPS 的 API（第 2 輪 reviewer 以拒絕所有請求的本機 server 觀察到，由 E24 確認整體可用）。本機的輔助服務以 `no_proxy` 排除。 |
| 清單上顯示目前走哪條路徑 | 日誌足以診斷。 |

## 3. 要做的內容

| 內容 | 對應的問題 |
| ---- | ---- |
| 直連 proxy：只在本機運作，用 DoH 查真實 IP 後轉送連線 | yt-dlp 沒有指定 DNS 的選項，但支援 proxy |
| 每次啟動 yt-dlp 前決定是否使用，並以環境變數傳入 | 查詢、下載與 ffmpeg 都要直接連線，而且使用者自訂的 `--proxy` 要優先 |
| 設定頁開關，預設關閉 | 不影響不需要的使用者 |

### 行為規則

- **R1 開關**：設定頁「下載」區塊新增「YouTube 下載直接連線」，預設關閉。關閉時不啟動 proxy、不發出 DoH 查詢，也不改變 yt-dlp 的環境變數。
- **R2 適用範圍**：主機名稱是 `youtube.com`、`youtu.be`、`youtube-nocookie.com` 或它們的子網域時適用，不分大小寫，也不看路徑，所以包含 `/live/`、`/embed/` 與頻道網址。影片資訊、播放清單、媒體選項與下載都適用，包含重試與帶 cookies 的那一次，以及 yt-dlp 交給 ffmpeg 的下載。使用哪個下載指令維持 `multi-site-download` 的規則。
- **R3 每次啟動時決定**：每次啟動 yt-dlp process 前讀取開關並決定路徑，該 process 期間不變。切換開關只影響之後啟動的 process，不中斷進行中的下載。
- **R4 事前檢查**：決定使用直接連線前，先以 DoH 查 `www.youtube.com` 的 A 紀錄，上限 3 秒。查詢失敗、逾時或沒有 A 紀錄時，這次 process 走原路徑，並從失敗當下起記住 60 秒；期間內啟動的 process 直接走原路徑，不再查詢。60 秒後重新檢查。只記在記憶體。
- **R5 proxy 的生命週期**：第一次需要時才開始監聽，同時多個呼叫共用同一次啟動，之後一直沿用到 App 結束。以下都算無法開始監聽：建立時拋錯、狀態變成 `.failed`、`.waiting` 或 `.cancelled`，或 3 秒內沒有進入 `.ready`。這時關閉該 listener，這次走原路徑，下次重新嘗試（不套用 60 秒）。每次呼叫都先檢查 listener 目前的狀態，正在啟動就等待同一次啟動，已經失效才重新啟動，不得回傳失效的埠。
- **R6 傳入方式與優先順序**：傳入三個環境變數：`https_proxy` 與 `http_proxy` 都是 `http://127.0.0.1:<埠>`（ffmpeg 只讀 `http_proxy`），`no_proxy` 是 `localhost,127.0.0.1,::1`。三者覆蓋 App 繼承到的同名變數。帶有 `--proxy` 的那個 yt-dlp process 以 `--proxy` 為準；下載指令裡的 `--proxy` 因此只影響下載，不影響查詢。直接連線不使用 macOS 的系統 proxy，包含 DoH 與直連 proxy 對外的連線。
- **R7 直連 proxy 的邊界**：只監聽 `127.0.0.1`，由系統分配埠號。只接受 HTTP `CONNECT`；其他請求直接關閉，不建立對外連線。不限制目標網域，因為 yt-dlp 會連到 YouTube 以外的輔助網域。
- **R8 名稱解析**：每個 `CONNECT` 的主機名稱都用 DoH 查 A 紀錄，上限 3 秒；再依序嘗試最多 3 個 IP，每個上限 3 秒。合計最多 12 秒，低於 yt-dlp 預設的 20 秒 socket timeout。查不到或全部連不上時回應 `502`，不改用系統 DNS。目標直接寫 IP 時也回應 `502`。
- **R9 DoH**：查詢 `https://1.1.1.1/dns-query`，直接用 IP，不需要先解析名稱。
- **R10 連線結束**：任一端關閉或出錯時，兩端都要關閉，不留下連線。yt-dlp 被取消時同樣適用。回應 `200` 之後發生的錯誤只能關閉連線，不得再寫入 `502` 或其他內容。
- **R11 取消優先**：下載在事前檢查期間被取消時，不得再啟動 yt-dlp process，任務也不得呈現為失敗或送出失敗通知。`DownloadManager` 收到 `YTDLPError.cancelled` 時一律保留任務目前的狀態，所以暫停後立即恢復的任務會維持等待中並重新下載。查詢維持現在的行為：不會中途取消。
- **R12 背景下載**：有連線經過直連 proxy 時，以 `ProcessInfo.beginActivity(.userInitiatedAllowingIdleSystemSleep)` 告知系統，全部結束後釋放，避免視窗最小化或被遮住時被 App Nap 節流。
- **R13 日誌**：每次啟動 YouTube 的 yt-dlp process 時，在檔案日誌（`LogFileManager.writeToFile`）記錄「提供直接連線」，或「走原路徑」與原因（查詢失敗、60 秒內曾失敗、proxy 無法啟動）。開關關閉時不記錄。寫「提供」是因為使用者的 `--proxy` 可能覆蓋它。

設定說明文字：「直接查詢 YouTube 的真實位址（使用 Cloudflare 1.1.1.1），不受系統 DNS 影響。適合 DNS 會把 YouTube 導到其他國家的情況；只能在國外觀看的影片可能無法下載。」

## 4. 模組與介面變更

### 新模組：`YouTubeDirectConnection`（`Tubify/Services/YouTubeDirectConnection.swift`）

```swift
actor YouTubeDirectConnection {
    static let shared: YouTubeDirectConnection   // 讀 UserDefaults.standard、正式 DoH 與檔案日誌

    typealias AddressResolver = @Sendable (_ host: String) async throws -> [String]

    /// 時間上限；預設值就是 R4、R5、R8 的秒數。
    struct Timing: Sendable {
        var lookup: Duration = .seconds(3)
        var connect: Duration = .seconds(3)
        var listenerStart: Duration = .seconds(3)
        var failureMemory: Duration = .seconds(60)
    }

    init(
        isEnabled: @escaping @Sendable () -> Bool,
        resolveAddresses: @escaping AddressResolver,
        timing: Timing = Timing(),
        makeListener: @escaping @Sendable () throws -> NWListener = { try YouTubeDirectConnection.loopbackListener() },
        log: @escaping @Sendable (String) -> Void
    )

    /// 啟動 yt-dlp 前要加入的環境變數；空字典代表走原路徑。
    func processEnvironment(for url: String) async -> [String: String]
}
```

它藏住開關、網域判斷、事前檢查、proxy 的生命週期、DoH 與轉送。正式呼叫端只需要 `processEnvironment(for:)`；`init` 的其他參數是測試接縫，`docs/tdd.md` §3 要求時間與外部邊界可以注入。

### 既有介面

| 介面 | 改動 |
| ---- | ---- |
| `YTDLPService.init` | 新增 `processEnvironmentProvider: (@Sendable (String) async -> [String: String])? = nil` |
| `YouTubeMetadataService.init` | 同上 |
| 兩個 service 的 `shared` | 傳入 `YouTubeDirectConnection.shared.processEnvironment(for:)` |
| `YouTubeMetadataService` 的 `runYTDLPProcess`、`runMediaOptionsInvocation`（private） | 新增 `url` 參數，不從引數陣列反推 |
| `DownloadManager.downloadSingleTask`（private）的錯誤處理 | `YTDLPError.cancelled` 不改變任務狀態，也不送失敗通知（R11） |
| `AppSettingsKeys.youtubeDirectConnection`、`AppSettingsDefaults.youtubeDirectConnection` | 新增，鍵值 `"youtubeDirectConnection"`，預設 `false` |

provider 預設為 nil，測試建立的 service 不會讀使用者的設定，也不會連網。

### 呼叫端用法

```swift
// 正式
static let shared = YTDLPService(
    processEnvironmentProvider: { await YouTubeDirectConnection.shared.processEnvironment(for: $0) }
)

// executeDownload 內，必須在 runningProcesses[operationID] = process 之前完成：
// 登記後才 await，這期間取消會對尚未啟動的 Process 呼叫 terminate() 而當掉
let extraEnvironment = await processEnvironmentProvider?(url) ?? [:]
environment.merge(extraEnvironment) { _, new in new }

// 測試：直接注入解析結果與短的時間上限
let connection = YouTubeDirectConnection(
    isEnabled: { true }, resolveAddresses: { _ in ["127.0.0.1"] },
    timing: .init(lookup: .milliseconds(200)), log: { _ in }
)
```

### 落選方案

- **yt-dlp plugin 改寫 `socket.getaddrinfo`**：不需要 proxy，但依賴 yt-dlp 的 Python 內部，而且 yt-dlp 交給 ffmpeg 的下載不會套用。
- **由兩個 service 各自加上 `--proxy`**：會和使用者自訂的 `--proxy` 重複，還要解析指令；開關與退路的判斷也會散在兩處。
- **接受的取捨**：接受 App 內多一個本機監聽埠，換取不改系統設定，並使用 yt-dlp 正式支援的介面。

### 受影響的消費者

| 消費者 | 處理 |
| ---- | ---- |
| `YTDLPServiceTests`、`YouTubeMetadataServiceTests` 以 `init(ytdlpPathProvider:)` 建立 service | 不受影響，新參數有預設值 |
| 使用 `shared` 的測試 | 不受影響：`YTDLPServiceTests` 只以 `attemptExecutor` 驅動 `executeDownloadFlow`，不啟動 process；`YouTubeMetadataServiceTests` 只呼叫解析與字串方法。T2 確認 |
| `DownloadManager.isValidYouTubeURL` 與 `URLValidationTests` | 不改；直接連線使用自己的網域判斷 |
| `DownloadManagerTests` 的 mock service | protocol 沒有改動；T2 要讓 `MockYTDLPService` 能在等待後拋出一次性的錯誤，E25 才寫得出來 |
| yt-dlp 啟動的 ffmpeg、JS runtime | 繼承環境變數，由 R6 涵蓋 |
| `SafariCookiesService` | 不受影響，只處理 cookies 引數 |
| `Tubify.xcodeproj` | T1 以 xcodegen 加入新檔案；`project.yml` 用資料夾收錄，不需要改 |
| Whispify callback、任務存檔格式 | 不受影響 |

## 5. 驗收範例

以下「解析結果」都由測試注入，不連網。

| 編號 | 前提與操作 | 預期 | 規則 |
| ---- | ---- | ---- | ---- |
| E1 | 開關關閉，查詢 YouTube URL 的環境變數 | 空字典；解析器沒有被呼叫，沒有日誌 | R1、R13 |
| E2 | 開關開啟，`watch`、`youtu.be`、`/live/`、`/embed/`、`/@channelname`、`m.youtube.com`、`WWW.YOUTUBE.COM` | 都含 R6 的三個變數；埠可以連線；日誌有「提供直接連線」 | R2、R6、R13 |
| E3 | 開關開啟，`https://x.com/a`、`https://notyoutube.com/watch?v=1`、`https://example.com/?u=youtube.com` | 空字典；解析器沒有被呼叫 | R2 |
| E4 | 開關開啟，解析器拋錯、回傳空陣列，或沒有回應 | 三種都是空字典；沒有回應時在上限內返回；日誌有原因 | R4、R13 |
| E5 | E4 之後解析器恢復正常：在失敗記憶期間內再查，以及期間過後再查 | 期間內是空字典，解析器沒有被呼叫；過後含 R6 的變數 | R4 |
| E6 | 經 proxy `CONNECT media.test:<上游埠>`，解析器回傳 `127.0.0.1`，上游回應固定內容 | 收到相同內容；`media.test` 是系統 DNS 查不到的名稱 | R8 |
| E7 | 傳送 `GET http://media.test/` | 連線關閉；上游沒有收到連線，解析器沒有被呼叫 | R7 |
| E8 | 解析器對 `media.test` 回傳空陣列、沒有回應，或目標是 `192.0.2.1:443` | 都收到 `502`；上游沒有收到連線 | R8 |
| E9 | 解析器回傳 `["127.0.0.2", "127.0.0.1"]`，前者沒有回應（macOS 上會等到逾時），後者有上游 | 逾時後收到上游內容 | R8 |
| E10 | 傳輸途中 client 斷線；另一次由上游重設連線 | 另一端都在 2 秒內看到連線關閉；client 收到的內容只有上游送出的位元組，沒有 `502` | R10 |
| E11 | 5 條連線同時各傳 20 MB | 內容雜湊都正確 | R10 |
| E12 | `YTDLPService.download` 搭配 fixture，fixture 以繼承的 `https_proxy` 抓 `media.test` 並寫出影片檔 | 下載成功，檔案內容等於上游內容 | R2、R6 |
| E13 | 同 E12，但解析器失敗 | fixture 沒有收到三個變數，其他環境變數和引數與開關關閉時相同 | R4 |
| E14 | 影片資訊、播放清單、媒體選項三種查詢，以及媒體選項因需登入而帶 cookies 的第二次查詢 | 每次 invocation 都收到三個變數 | R2 |
| E15 | 下載的事前檢查等待中取消任務 | fixture 沒有被啟動，錯誤為 `YTDLPError.cancelled` | R11 |
| E16 | 真實 YouTube 下載，開關開啟；另一次在指令加上 `--download-sections "*0-10"` | yt-dlp 與 ffmpeg 只連到 `127.0.0.1`；Tubify 連到的 IP 不是系統 DNS 給的代理 IP；記錄不帶 cookies 的第一次是否成功 | R2、R6、R8 |
| E17 | 同一支影片，開關關閉 | yt-dlp 直接連到系統 DNS 給的 IP | R1 |
| E18 | 開關開啟，前景與最小化各下載 3 次 `aqz-KE-bpKQ` 的 1080p 影像（`-f 299`，269 MiB）；指令加上 `--sleep-interval 180`，最小化那組在傳輸開始前已最小化約 3 分鐘 | 最小化的速度中位數不低於前景的 70% | R12 |
| E19 | 開關開啟，下載指令加上 `--proxy http://127.0.0.1:9` | 查詢成功，下載失敗，錯誤指向埠 9 | R6 |
| E20 | 進行中的傳輸期間把開關關掉，再查一次環境變數 | 傳輸內容完整；新的查詢是空字典 | R3 |
| E21 | `makeListener` 第一次回傳綁定到已被佔用的 loopback 埠的 listener（狀態會變成 `.failed`，不會拋錯），第二次正常 | 第一次在上限內返回空字典且日誌有原因；緊接著第二次含 R6 的變數 | R5、R13 |
| E22 | 5 個呼叫同時第一次查詢；之後取消該 listener，等它的狀態變成 `.cancelled` 再查一次 | 5 個埠相同，`makeListener` 只被呼叫一次；取消後得到可以連線的新埠 | R5 |
| E23 | 檢查正式 listener 的設定，並在 E16 記錄 `lsof` 的 LISTEN 位址 | 指定的本機端點是 `127.0.0.1`；`lsof` 只有 `127.0.0.1:<埠>` | R7 |
| E24 | 開關開啟，真實查詢 `http://www.youtube.com/playlist?list=…` | 成功展開播放清單，且該次查詢的日誌是「提供直接連線」 | R7 |
| E25 | `DownloadManager` 搭配 mock service：下載等待中暫停後立即恢復，另一次移除任務；mock 接著拋出 `YTDLPError.cancelled` | 恢復的任務沒有變成失敗，並重新下載；兩種情況都沒有失敗通知 | R11 |

## 6. 探針結果與待驗證

探針是拋棄式程式，沒有留在 repo；2026-12-24 於使用者的 Mac 執行。

| 問題 | 結果 | 結論 |
| ---- | ---- | ---- |
| Swift（Network.framework）proxy 的速度與負擔 | 269.14 MiB 以 45.73 MiB/s 完成，proxy 的 CPU 時間約 2.2 秒（`out.txt` A） | 夠用 |
| yt-dlp 是否接受 `https_proxy` 環境變數 | 可以，查詢與下載都經過 proxy（`out.txt` A、C） | 採用環境變數 |
| `--proxy` 是否優先於環境變數 | 是，錯誤指向 `--proxy` 的埠 9（`out.txt` B） | R6 不需要額外判斷 |
| DoH 查詢耗時 | 6～49 毫秒（`out.txt` C、`connfail.log`） | 不需要快取 |
| DoH 被擋又沒有事前檢查 | yt-dlp 35 秒後才失敗（`probe_e.out`） | 需要 R4 |
| 只監聽 loopback | `lsof` 顯示 `127.0.0.1:<埠> (LISTEN)`（`out.txt`） | R7 可行 |
| 測試 fixture 能否用 shell 走 proxy | `curl -x "$https_proxy" --proxytunnel http://media.test:<埠>/x` 取得上游內容（`probe_d.out`） | E12 可行 |
| yt-dlp 交給 ffmpeg 的下載是否經過 proxy | 只設 `https_proxy` 時，ffmpeg 直接連到國外代理 IP；同時設 `http_proxy` 時只連到 `127.0.0.1`。片段下載耗時從 8 秒變 2 秒（`probe_f.out`，各一次） | R6 要傳兩個變數 |
| 連線結束時的錯誤 | 每條連線結束時，Network.framework 常回報 `Network is down` 或 `Connection reset`，都在回應 `200` 之後（`probe_f.out`） | R10：這時只能關閉連線 |

**待驗證**

- **視窗最小化時的速度（R12）**：探針是命令列程式，不受 App Nap 影響。由 T3 驗證 E18；沒有達標時停下來，把量測結果交給使用者決定。被遮住的情況由同一個機制涵蓋，不另外量測。
- **現況的整體下載速度**：不帶 cookies 時被 YouTube 擋下，沒有對照數字。不影響計畫。

## 7. 實作順序與依賴

T1（直連 proxy 模組）→ T2（接上兩個 service、設定與規格）→ T3（真實下載驗收）。沒有未完成的前置工作。
