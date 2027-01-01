# 多網站下載（`multi-site-download`）

## Purpose

接受任何格式正確的 URL 進入佇列，並依網址分流 YouTube 與非 YouTube 的下載指令。

## Requirements

### Requirement: Accept any valid URL into the download queue

The system SHALL accept any URL that passes basic format validation (a well-formed `http://` or `https://` address that is not a markdown link) into the download queue, regardless of which site it points to. The system SHALL NOT reject a URL solely because it is not a YouTube address.

#### Scenario: Non-YouTube URL is accepted

- **WHEN** the user adds a valid non-YouTube URL such as an x.com or Instagram post
- **THEN** the system adds it to the download queue and does not return a "not a YouTube URL" error

#### Scenario: Malformed input is still rejected

- **WHEN** the user adds an input that fails basic format validation
- **THEN** the system rejects it and reports a format error

##### Example: validation outcomes

| Input | Expected Outcome |
| ----- | ---------------- |
| `https://www.youtube.com/watch?v=dQw4w9WgXcQ` | accepted |
| `https://x.com/user/status/123` | accepted |
| `https://www.instagram.com/p/abc123/` | accepted |
| `ftp://example.com/file` | rejected: format error |
| `[text](https://x.com/a)` | rejected: format error |

---

### Requirement: Route the download command by site

When starting a download, the system SHALL select the download command template based on the task URL. For YouTube URLs the system SHALL use the existing user-configurable download command. For non-YouTube URLs the system SHALL use a generic download command. The command assembly for YouTube URLs SHALL be unchanged from prior behavior.

A "YouTube URL" means a URL recognized as one of the supported YouTube forms — a `youtube.com` watch URL, a `youtu.be` short link, a `youtube.com` playlist URL, or a `youtube.com` shorts URL (the same set the existing YouTube recognition rules match). Every other URL that passes format validation — including YouTube-domain shapes outside those forms, such as a `youtube.com/@channel` URL or a watch URL carrying only `list=` with no `v=` — SHALL be classified as non-YouTube and SHALL use the generic download command.

#### Scenario: YouTube URL uses the existing command

- **WHEN** a download starts for a YouTube URL
- **THEN** the system uses the existing configurable download command template

#### Scenario: Non-YouTube URL uses the generic command

- **WHEN** a download starts for a non-YouTube URL
- **THEN** the system uses the generic download command template

##### Example: command routing

| Task URL | Command template used |
| -------- | --------------------- |
| `https://www.youtube.com/watch?v=dQw4w9WgXcQ` | configurable download command |
| `https://youtu.be/dQw4w9WgXcQ` | configurable download command |
| `https://www.youtube.com/@channelname` | generic download command (unsupported YouTube-domain shape) |
| `https://x.com/user/status/123` | generic download command |
| `https://www.instagram.com/reel/abc123/` | generic download command |

---

### Requirement: YouTube-specific handling is gated to YouTube URLs

YouTube-specific handling — playlist detection and expansion, the "download the single video or the whole playlist?" prompt for mixed video-and-playlist URLs, and the `i.ytimg.com` thumbnail prefetch derived from an extracted video ID — SHALL be applied only to YouTube URLs. For a non-YouTube URL the system SHALL treat it as a single download task and SHALL NOT prefetch a YouTube-derived thumbnail, even when the URL incidentally contains tokens such as `list=` or an 11-character path segment.

#### Scenario: Non-YouTube URL is treated as a single task

- **WHEN** the user adds a non-YouTube URL that incidentally contains a `list=` query parameter
- **THEN** the system enqueues it as a single download task and does not trigger playlist expansion or the video-or-playlist prompt

#### Scenario: Non-YouTube URL gets no YouTube thumbnail

- **WHEN** the user adds a non-YouTube URL whose path contains an 11-character segment
- **THEN** the system does not set an `i.ytimg.com` thumbnail and relies on metadata for any thumbnail

##### Example: handling by site

| Task URL | Playlist/prompt path | ytimg thumbnail prefetch |
| -------- | -------------------- | ------------------------ |
| `https://www.youtube.com/playlist?list=PL123` | yes (playlist) | n/a |
| `https://www.youtube.com/watch?v=abc12345678` | no | yes |
| `https://example.com/feed?list=summer` | no (single task) | no |
| `https://www.instagram.com/reel/Cabc1234def/` | no (single task) | no |

---

### Requirement: Generic download command is a fixed constant

The generic download command SHALL be a fixed application constant. The system SHALL NOT persist it to user settings and SHALL NOT expose it for editing in the settings UI. The generic command SHALL be a complete, executable download-backend command of the same structure as the built-in default YouTube download command (the `AppSettingsDefaults.downloadCommand` constant, not the user-edited value) — it SHALL include the same browser-cookies argument and the URL placeholder used by the download backend — and SHALL differ from that default only in the format-selection argument. Because the generic command is a fixed constant, it SHALL NOT track any user edits the operator makes to the YouTube download command. The generic command SHALL NOT be a bare format selector or any other fragment that the download backend cannot execute on its own.

#### Scenario: Generic command is not user-editable

- **WHEN** the user opens the settings screen
- **THEN** only the existing YouTube download command is shown and editable, and the generic command is not presented as an editable field

#### Scenario: Generic command is a complete executable command

- **WHEN** a non-YouTube download runs with the generic command
- **THEN** the command passed to the download backend is a full invocation (backend executable, browser-cookies argument, format-selection argument, and the resolved URL), not a bare format selector

##### Example: structural parity with the default YouTube command

| Aspect | Default YouTube command (`AppSettingsDefaults.downloadCommand`) | Generic command |
| ------ | --------------- | --------------- |
| backend executable | present | present (same) |
| browser-cookies argument | present | present (same) |
| URL placeholder | present | present (same) |
| format-selection argument | YouTube-optimized (mp4/m4a, non-VP9 first) | generic (e.g. `bv*+ba/b`) — the only difference |

---

### Requirement: Default YouTube format prefers codecs macOS can preview

The default YouTube download command SHALL prefer non-VP9 video formats, because VP9 video in an mp4 container cannot be decoded by macOS Quick Look or QuickTime (Finder shows only a generic icon). Every alternative before the final fallback SHALL exclude video codecs starting with `vp` (`vp09...` for HLS, `vp9` for DASH), so AV1 and H.264 remain available as backups for each other. The selector SHALL end with the unrestricted fallback `bv*+ba/b`, so a video that only offers VP9 still downloads instead of failing.

An unmodified previous default command stored in user settings SHALL be migrated to the current default; a customized command SHALL be preserved.

#### Scenario: Best mp4 format is VP9

- **WHEN** a YouTube video's highest-bitrate mp4 format is VP9 (for example the Premium 1080p HLS format `616`, `vp09.00.40.08`) and AV1 or H.264 formats also exist
- **THEN** the download selects the best non-VP9 video format instead

##### Example: format selection (verified manually with `yt-dlp --print`, 2026-11-08)

| Video | Previous default selected | Current default selects |
| ----- | ----- | ----- |
| `ooAlwKl2GWI` | `616+140-3` (VP9 1080p, no Finder preview) | `399+140-3` (AV1 1080p) |
| `aqz-KE-bpKQ` (4K) | — | `401+258` (AV1 2160p) |

---

### Requirement: User-facing copy is site-neutral

User-facing copy that previously referred specifically to YouTube SHALL be presented in neutral video terms, so that the interface does not imply YouTube-only support.

#### Scenario: Empty state uses neutral copy

- **WHEN** the user views the empty state prompt for adding URLs
- **THEN** the prompt refers to video links generally rather than YouTube specifically

---

### Requirement: 失敗任務可以送到 Downie

yt-dlp 不支援的網頁可能是 Downie 抓得到的，因此系統 SHALL 讓使用者把失敗任務的原連結交給 Downie 4 另外下載。

- 下載項目的右鍵選單 SHALL 在以下全部成立時，於「在瀏覽器中打開」之後顯示「送到 Downie」，否則 SHALL NOT 顯示這一項：任務狀態是 `failed`；網址解析得出 host，且 host 不屬於 YouTube 網域；macOS 找得到 Downie 4（`com.charliemonroe.Downie-4`）。
- YouTube 網域依 host 判斷：`youtube.com`、`youtu.be`、`youtube-nocookie.com` 與它們的子網域。這和本規格分流下載指令用的 "YouTube URL" 不同：`youtube.com/live/` 與頻道網址雖然使用通用指令，仍屬於 YouTube 網域，不顯示。
- 送出時 SHALL 直接以 Downie 4 開啟任務的網址，不經過預設瀏覽器。合法的網址 SHALL 一字不變；含有不合法字元（例如中文）時 SHALL 只轉換這些字元（網域轉成 punycode，其他部分用百分比編碼），既有的 `%XX` SHALL NOT 再次編碼。已知限制：含不合法字元的網址若另有 `%25` 後接兩個十六進位字元，`%25` 可能被還原成 `%`。
- 送出成功或失敗都 SHALL NOT 改變任務的狀態、錯誤訊息與清單位置；系統不追蹤 Downie 的下載結果。
- 送出失敗時 SHALL 顯示標題為「無法送到 Downie」的提示並寫入系統 log。找不到 Downie 4 時內容是「找不到 Downie 4。」，macOS 回報錯誤時是該錯誤的說明。送出成功時不另外提示。

#### Scenario: 送出失敗任務的連結

- **WHEN** 已安裝 Downie 4，使用者在非 YouTube 網域的失敗任務按「送到 Downie」
- **THEN** Downie 4 收到該任務的連結，任務仍是失敗，可以重試或再送一次

#### Scenario: 不顯示選項

- **WHEN** 任務不是 `failed`、host 屬於 YouTube 網域、網址沒有 host，或沒有安裝 Downie 4
- **THEN** 右鍵選單沒有「送到 Downie」

#### Scenario: 送出失敗

- **WHEN** 選單顯示後 Downie 4 被刪除，或 macOS 回報開啟失敗
- **THEN** 系統顯示「無法送到 Downie」與原因，任務不變

##### Example: 失敗任務的網址與選項

| 任務網址（已安裝 Downie 4） | 顯示「送到 Downie」 | 送出的連結 |
| ---- | ---- | ---- |
| `https://cdn.example.com/a/index.m3u8?token=x%2Fy&u=x%252Fy` | 是 | 一字不變 |
| `https://example.com/?q=影片&t=x%2Fy` | 是 | `https://example.com/?q=%E5%BD%B1%E7%89%87&t=x%2Fy` |
| `https://example.com/?u=youtu.be/abc` | 是，host 不是 YouTube | 一字不變 |
| `https://www.youtube.com/live/abc` | 否 | — |
| `https://m.youtube.com/@name` | 否 | — |

## 來源 change

- 2026-06-29-route-download-command-by-site（詳見 [completed-tasks.md](../completed-tasks.md)）
- [2027-01-01-send-to-downie](../design/2027-01-01-send-to-downie.md)（「失敗任務可以送到 Downie」）

## 對應程式碼

- `Tubify/Models/AppSettings.swift`
- `Tubify/Services/DownieHandoff.swift`
- `Tubify/Services/YouTubeDirectConnection.swift`（`isYouTubeHost`）
- `Tubify/ViewModels/DownloadManager.swift`
- `Tubify/Views/ContentView.swift`
- `Tubify/Views/DownloadItemView.swift`
- `Tubify/Views/EmptyStateView.swift`
- `TubifyTests/AppSettingsMigratorTests.swift`
- `TubifyTests/DownloadManagerTests.swift`
- `TubifyTests/DownieHandoffTests.swift`
