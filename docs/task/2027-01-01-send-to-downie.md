# send-to-downie 任務

> 計畫：[../design/2027-01-01-send-to-downie.md](../design/2027-01-01-send-to-downie.md)（以下的 R／E 編號都指計畫中的行為規則與驗收範例）　術語：[../design/glossary.md](../design/glossary.md)

| 編號 | 目標 | 依賴 | 狀態 | 層級 |
| ---- | ---- | ---- | ---- | ---- |
| T1 | 非 YouTube 網域的失敗任務可以送到 Downie 4 | — | 已完成 | 必要 |

- [x] **T1** 非 YouTube 網域的失敗任務可以從右鍵選單送到 Downie 4
  - [x] 新增 `DownieHandoff`，並加入 Xcode 專案；`isYouTubeHost` 改為 internal（計畫 §4）
  - [x] `DownloadItemView` 右鍵選單加入「送到 Downie」與送出失敗的提示（R1、R2、R4）
  - [x] 同步文件：`docs/specs/multi-site-download.md` 新增 requirement、來源 change 與對應程式碼；`docs/specs/README.md` 的該規格摘要；`docs/tdd.md` 的隔離方式與手動驗收清單；`AGENTS.md` 的 Services 清單；根目錄 `README.md` 的功能清單。新 requirement 要寫明依 host 判斷 YouTube 網域，不是該規格的 YouTube URL
  - [x] 使用者手動驗收

**不在範圍**：計畫 §2 的項目；修改下載、重試或網址分流。

**介面變更**：計畫 §4 的 `DownieHandoff` 與 `isYouTubeHost`。沒有其他消費者要跟著改。

**依賴與開工條件**：無，可直接開工。

**驗證層級**

- 單元測試（離線，新增案例）：對 `DownieHandoff` 注入 `locateApp` 與 `open`，不使用 `.live`。`canSend` 驗 E1、E3–E6、E10；`send` 驗 E1、E2、E9 送出的連結與任務不變，以及 E7 的兩種失敗。
- 完整測試與建置：執行 `docs/tdd.md` 的完整測試，當迴歸。
- 手動驗收（使用者執行）：repo 沒有 UI 自動化層，測試規範也禁止碰外部 App，所以「選單 → 真的 Downie 4」由使用者驗收，已和使用者確認。
  1. 正向：貼上 E1 的連結，等它失敗，右鍵按「送到 Downie」，確認 Downie 收到，任務仍在清單中。
  2. 正向：完全結束 Downie 後再送一次，確認 Downie 啟動並收到連結（E8）。
  3. 負向：確認未失敗的任務右鍵選單沒有「送到 Downie」。

  結果（2027-01-01，使用者回報）：三項都正常，包含 Downie 未執行時送出連結（E8）。

  E7 的提示畫面不實機製造失敗，以單元測試驗錯誤內容，提示的呈現與寫入 log 由 code review 確認。

**驗收條件**：E1–E10 依上述層級通過；手動結果記在本文件。手動驗收未執行就列為未執行，T1 不勾選完成；E8 不通過時 T1 維持未完成，回報使用者決定做法（計畫 §6）。
