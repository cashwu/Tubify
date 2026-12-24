# youtube-direct-connection 任務

> 計畫：[../design/2026-12-24-youtube-direct-connection.md](../design/2026-12-24-youtube-direct-connection.md)（以下的 R／E 編號都指計畫中的行為規則與驗收範例）　術語表：[../design/glossary.md](../design/glossary.md)

| 編號 | 目標 | 依賴 | 狀態 | 層級 |
| ---- | ---- | ---- | ---- | ---- |
| T1 | 直連 proxy 模組 | — | 已實作 | 必要 |
| T2 | 接上 yt-dlp、設定開關與規格 | T1 | 已實作 | 必要 |
| T3 | 真實下載驗收 | T2 | 已完成（範圍縮小） | 必要 |

- [x] **T1** 直連 proxy 模組

**目標**：`YouTubeDirectConnection` 可以單獨運作：依開關、URL 與事前檢查決定環境變數，並提供可用的直連 proxy。

**範圍**

- [x] `AppSettingsKeys`／`AppSettingsDefaults` 新增 `youtubeDirectConnection`。
- [x] 實作 `YouTubeDirectConnection`（R1～R8、R10、R12、R13）與正式的 DoH 解析（R9）。
- [x] 以 xcodegen 把新檔案加入 `Tubify.xcodeproj`，確認 diff 只有新增的檔案。

**不在範圍**：接到兩個 service、設定頁 UI。

**介面變更**：計畫 §4 的新模組與設定鍵。沒有既有的消費者。

**依賴與開工條件**：無。

**驗收**：E1～E11、E20～E22，以及 E23 的 listener 設定。日誌以注入的 `log` 驗證，不讀寫真實的日誌目錄。R12 的開始與釋放成對、R6 的「不使用系統 proxy」沒有離線接縫，由 code review 確認。DoH 回應的解析以固定 JSON 測試，包含只有 CNAME、`Status` 不是 0，以及多筆 A 紀錄。

**驗證層級**：單元測試，新增案例；上游是測試自己開的 loopback listener，時間上限以 `Timing` 縮短。工具可能探測新開的 loopback 埠，測試只計算自己登記過的連線（`docs/tdd.md`「在 T3 Code 等工具內執行測試」）。

**完成紀錄**（2026-12-24）

- 驗收範例都有對應測試：`YouTubeDirectConnectionTests`（E1～E11、E20～E23、DoH 解析）。
- `preferNoProxies` 只是優先直連：目標拒絕連線時，macOS 仍會改走系統 proxy（以本機 SOCKS proxy 的拋棄式程式觀察到）。實作因此在連上後檢查連線是否經過 proxy，是就視為失敗（R6）。這一段沒有離線接縫，也沒有在設了系統 proxy 的 Mac 上驗證。
- R12 的開始與釋放由 code review 確認；真實 DoH 只用 `curl` 核對過回應格式，實際連線由 T3 驗證。
- 一併修正 `YouTubeMetadataService.runYTDLPProcess`：yt-dlp 結束瞬間重複 resume 造成的當機、stderr 超過管道緩衝區時查詢卡住；並刪除沒有呼叫端的 `fetchSubtitles`、`fetchAudioTracks`。

---

- [x] **T2** 接上 yt-dlp、設定開關與規格

**目標**：使用者可以在設定開啟直接連線，查詢與下載都會套用。

**範圍**

- [x] 兩個 service 的 `init` 新增 `processEnvironmentProvider`，`shared` 傳入正式實作。
- [x] `executeDownload` 與 `runYTDLPProcess` 套用環境變數，後者新增 `url` 參數。`executeDownload` 在登記 `runningProcesses` 之前取得（R11，原因見計畫 §4）。
- [x] `DownloadManager` 收到 `YTDLPError.cancelled` 時保留任務狀態，不送失敗通知（R11）。先寫 E25 的回歸測試並確認失敗。
- [x] 設定頁新增開關與說明文字（R1）。
- [x] 新增 `docs/specs/youtube-direct-connection.md`，更新 `docs/specs/README.md`、`docs/README.md`（規格份數與術語表）、`docs/design/README.md`（含術語表）、`docs/tdd.md` §3 的可注入介面、`docs/specs/download-reliability.md` 的取消行為（R11）、`README.md` 的設定選項，以及 `AGENTS.md` 的 Services 清單。

**介面變更**：計畫 §4 的兩個 `init` 與 `shared`；`DownloadManager` 只改內部行為。

**依賴與開工條件**：T1。

**驗收**：E12～E15、E25；既有測試全部通過，並確認使用 `shared` 的測試沒有啟動 process。設定頁的排版以手動檢視確認。

**驗證層級**：以 fixture 啟動真實子程序的 service 測試，是本專案日常測試中最接近真實串接的一層。正向 E12、E14，負向 E13、E15、E25（E25 以 mock service 驗證狀態），都是新增案例。

**完成紀錄**（2026-12-24）

- 驗收範例都有對應測試：`YouTubeDirectConnectionTests`（E12、E13、E15）、`YouTubeMetadataServiceTests`（E14）、`DownloadManagerTests`（E25）。E12、E14 另外驗證會覆蓋 App 繼承到的同名變數（R6）。
- 把兩個 `shared` 的 provider 暫時換成會當掉的版本後執行測試，沒有觸發，確認使用 `shared` 的測試沒有啟動 process。
- 設定頁以拋棄式測試畫成圖檢視（淺色外觀），開關與說明文字的排版正常。
- `shared` 有沒有接上正式的直接連線，沒有自動測試（測試不得使用正式設定與連線），由 T3 的 E16、E24 驗證。

---

- [x] **T3** 真實下載驗收

**目標**：確認在使用者的網路環境中真的走直接連線，且背景下載不變慢。

**範圍**

- [x] 由 Claude 以 Release build 執行 E16，並記錄 E23 的 `lsof` 結果。E17～E19、E24 依使用者決定不執行（見完成紀錄）。
- [ ] E18 沒有達標時，依計畫 §6 停下來交給使用者決定。（未執行）
- [x] 把觀察結果寫進本文件，更新狀態。

**執行方式**：

1. 確認 Tubify 沒有進行中的任務，再請使用者結束執行中的 Tubify；備份 `com.tubify.app` 的設定與 `tasks.json`。
2. 把下載資料夾改到暫存目錄，寫入該案例要用的下載指令，並記錄完整指令。
3. 以 `open -a <Release build 的路徑> 'tubify://download?url=…'` 觸發，避免開到 `/Applications` 的舊版；記錄執行中的 process 路徑，以及該 build 有沒有完整磁碟存取權限。
4. 用 `lsof` 記錄 yt-dlp、ffmpeg 與 Tubify 的連線對象。E18 在觸發後才最小化，因為觸發時 App 會把視窗帶到前景。
5. 出現媒體選擇視窗時由 Claude 操作；無法操作時請使用者按下載。
6. 重複下載同一支影片前，先移除任務與檔案，否則會被當成重複網址或沿用舊檔。
7. 結束後還原設定與存檔，刪除下載的檔案。

**介面變更**：無。

**依賴與開工條件**：T2。使用者已同意由 Claude 執行真實下載（2026-12-24）。

**驗收**：E16～E19、E23、E24，附上量測數字。

**驗證層級**：外部環境（真實 YouTube 與使用者的網路）。

**完成紀錄**（2026-12-24）

使用者在驗收途中縮小範圍：只確認能正常下載，且流量經由直連 proxy 出去。

- **E16 通過**（`5356354` 的 Release build，沒有完整磁碟存取權限，影片 `aqz-KE-bpKQ`）：
  - 完整下載：不帶 cookies 第一次就成功，檔案 732.5 MB；影像 669.04 MiB 花 33 秒，20.07 MiB/s。
  - 片段下載（`--download-sections "*0-10"`）：成功，檔案 9.8 MB。
  - 兩次的 yt-dlp（片段下載時還有 ffmpeg）都只連到 `127.0.0.1`。Tubify 連到 `1.1.1.1` 與 `142.250.157.91`、`142.251.152.4`、`203.66.155.204` 等位址，沒有系統 DNS 給的代理 IP（`209.23.46.2`、`87.120.102.2`、`199.244.183.211`）。
  - 日誌在兩次查詢與一次下載都記錄「提供直接連線」。
- **E23 通過**：`lsof` 的 LISTEN 位址只有 `127.0.0.1:<埠>`。
- **E17 沒有正式執行**：設定誤寫的一次測試中，開關關閉時 yt-dlp 直接連到上述代理 IP，和預期相同；該次下載沒有跑完。
- **未執行**：E18（最小化時的速度，R12 因此沒有實測）、E19（`--proxy` 優先）、E24（`http://` 播放清單）。
- **範圍外的既有問題**：以 URL Scheme 加入影片時，媒體選擇視窗有時不出現，任務停在「等待選擇下載選項」。開關開啟或關閉都會發生，沒有 T1、T2 變更的 1.2.6 也重現過（2 次中 1 次）。原因是連結多開的視窗關閉後，選擇請求沒有交還給留下的視窗；之後已修正（規格見 `docs/specs/download-ui-workflows.md`「Newer UI session closes while an older one remains」）。
