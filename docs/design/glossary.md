# 術語表

`docs/design/` 與 `docs/task/` 共用的名詞。名詞衝突時以本表為準。

| 術語 | 定義 | 程式碼名稱 | 備註 |
|---|---|---|---|
| 直接連線 | yt-dlp 經由直連 proxy 連到 YouTube 真實 IP 的路徑 | `YouTubeDirectConnection`、`youtubeDirectConnection` | 設定頁顯示「YouTube 下載直接連線」；不叫「繞過」 |
| 原路徑 | yt-dlp 不經直連 proxy、使用系統 DNS 的連線方式 | — | 開關關閉或事前檢查失敗時使用 |
| 直連 proxy | Tubify 在 `127.0.0.1` 上執行的 HTTP `CONNECT` proxy | `YouTubeDirectConnection` 內部 | 和使用者自訂的 `--proxy` 不同 |
| 事前檢查 | 啟動 yt-dlp 前以 DoH 查詢 `www.youtube.com`，決定這次走哪條路徑 | `processEnvironment(for:)` 內部 | 失敗後有失敗記憶 |
| DoH | DNS over HTTPS，以 HTTPS 查詢 DNS | `AddressResolver` 的正式實作 | 固定使用 Cloudflare 1.1.1.1 |
| YouTube 網域 | `youtube.com`、`youtu.be`、`youtube-nocookie.com` 與它們的子網域，決定是否適用直接連線、是否提供送到 Downie | `YouTubeDirectConnection.isYouTubeHost` | 比 YouTube URL 廣 |
| YouTube URL | 符合 `multi-site-download` 規格所列形式的網址，決定使用哪個下載指令 | `DownloadManager.isValidYouTubeURL` | 不含 `/live/`、`/embed/` 與頻道網址 |
| 失敗記憶 | 事前檢查失敗後 60 秒內直接走原路徑 | `Timing.failureMemory` | |
| 送到 Downie | 把失敗任務的原連結交給 Downie 4，由它另外下載；Tubify 不追蹤結果 | `DownieHandoff` | 不叫「匯出」「轉移」；任務會留在清單；send-to-downie T1 新增 |
