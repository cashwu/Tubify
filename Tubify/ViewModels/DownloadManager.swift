import AVFoundation
import Foundation
import SwiftUI

/// URL 驗證結果
enum URLValidationResult {
    case success
    case invalidFormat      // 格式不正確（如 markdown 連結）
    case alreadyExists     // 已在佇列中
}

/// 媒體選項選擇請求（字幕 + 音軌）
struct MediaSelectionRequest: Identifiable {
    let id: UUID
    let tasks: [DownloadTask]
    let availableSubtitles: [SubtitleTrack]
    let availableAudioTracks: [AudioTrack]
    let videoTitle: String?  // 單一影片為標題，播放清單為 nil

    init(
        id: UUID = UUID(),
        tasks: [DownloadTask],
        availableSubtitles: [SubtitleTrack],
        availableAudioTracks: [AudioTrack],
        videoTitle: String?
    ) {
        self.id = id
        self.tasks = tasks
        self.availableSubtitles = availableSubtitles
        self.availableAudioTracks = availableAudioTracks
        self.videoTitle = videoTitle
    }
}

/// 任務改名的結果
enum TaskRenameResult: Equatable {
    case unchanged
    case renamed
    case failed(String)
}

/// 影片或播放清單選擇請求
struct VideoOrPlaylistChoiceRequest: Identifiable {
    let id = UUID()
    let urlString: String
    let callbackScheme: String?
    let requestId: String?
}

/// 播放清單選集請求
struct PlaylistSelectionRequest: Identifiable {
    let id = UUID()
    let playlistTitle: String
    let videos: [VideoInfo]
    let placeholderTaskId: UUID
    let callbackScheme: String?
    let requestId: String?
}

/// 已下載檔案的檢視與清理操作（可注入以供測試使用）
struct DownloadedFileInspector {
    /// 媒體檔的實際長度（秒）；無法判讀時回傳 nil
    var duration: (String) async -> TimeInterval?
    /// 將檔案移到垃圾桶
    var trash: (String) throws -> Void

    static let live = DownloadedFileInspector(
        duration: { path in
            // AVFoundation 不支援的容器格式回傳 nil
            guard let duration = try? await AVURLAsset(url: URL(fileURLWithPath: path)).load(.duration),
                  duration.isNumeric else {
                return nil
            }
            return duration.seconds
        },
        trash: { path in
            try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
        }
    )
}

/// 下載管理器
@Observable
@MainActor
class DownloadManager {
    static let shared = DownloadManager()

    /// 所有下載任務
    var tasks: [DownloadTask] = []

    /// 是否正在下載
    var isDownloading: Bool = false

    /// 是否全部暫停
    var isAllPaused: Bool = false

    /// 目前下載中的任務（支援同時多個）
    var currentTasks: Set<UUID> = []

    /// 媒體選項選擇回調（由 UI 設置）
    var onMediaSelectionNeeded: ((MediaSelectionRequest) -> Void)?

    /// 播放清單選集回調（由 UI 設置）
    var onPlaylistSelectionNeeded: ((PlaylistSelectionRequest) -> Void)?

    /// 影片或播放清單選擇回調（由 UI 設置）
    var onVideoOrPlaylistChoiceNeeded: ((VideoOrPlaylistChoiceRequest) -> Void)?

    private var unresolvedMediaRequests: [MediaSelectionRequest] = []
    private var unresolvedPlaylistRequests: [PlaylistSelectionRequest] = []
    private var unresolvedVideoOrPlaylistRequests: [VideoOrPlaylistChoiceRequest] = []
    private var deliveredRequestIDsBySession: [UUID: Set<UUID>] = [:]
    /// 開啟中的 UI session 與各自的 callback，最後一個是目前接收選擇請求的 session。
    private var uiSessions: [UISession] = []
    private var activeUISessionID: UUID? { uiSessions.last?.id }

    private struct UISession {
        let id: UUID
        let onMediaSelectionNeeded: ((MediaSelectionRequest) -> Void)?
        let onPlaylistSelectionNeeded: ((PlaylistSelectionRequest) -> Void)?
        let onVideoOrPlaylistChoiceNeeded: ((VideoOrPlaylistChoiceRequest) -> Void)?
    }

    private var didRecoverPersistedTasks = false

    /// 持久化服務（可注入以供測試使用）
    private let persistenceService: PersistenceServiceProtocol
    private let metadataService: YouTubeMetadataServiceProtocol
    private let ytdlpService: YTDLPServiceProtocol
    private let notificationService: NotificationServiceProtocol
    private let fileInspector: DownloadedFileInspector
    private let defaults: UserDefaults
    private let metadataRetryDelay: Duration
    private let metadataFailureLogger: (String) -> Void

    /// 設定（使用 UserDefaults 直接讀取，避免與 @Observable 衝突）
    var downloadCommand: String {
        get { defaults.string(forKey: AppSettingsKeys.downloadCommand) ?? AppSettingsDefaults.downloadCommand }
        set { defaults.set(newValue, forKey: AppSettingsKeys.downloadCommand) }
    }

    var downloadFolder: String {
        get { defaults.string(forKey: AppSettingsKeys.downloadFolder) ?? AppSettingsDefaults.downloadFolder }
        set { defaults.set(newValue, forKey: AppSettingsKeys.downloadFolder) }
    }

    var maxConcurrentDownloads: Int {
        get {
            let value = defaults.integer(forKey: AppSettingsKeys.maxConcurrentDownloads).nonZeroOrDefault(AppSettingsDefaults.maxConcurrentDownloads)
            return min(max(value, 1), 5) // 限制在 1-5 之間
        }
        set { defaults.set(min(max(newValue, 1), 5), forKey: AppSettingsKeys.maxConcurrentDownloads) }
    }

    private var downloadTask: Task<Void, Never>?

    /// 正式環境初始化
    private convenience init() {
        self.init(persistenceService: PersistenceService.shared)
    }

    /// 可注入初始化（供測試使用）
    init(
        persistenceService: PersistenceServiceProtocol,
        metadataService: YouTubeMetadataServiceProtocol = YouTubeMetadataService.shared,
        ytdlpService: YTDLPServiceProtocol = YTDLPService.shared,
        notificationService: NotificationServiceProtocol = NotificationService.shared,
        fileInspector: DownloadedFileInspector = .live,
        defaults: UserDefaults = .standard,
        metadataRetryDelay: Duration = .seconds(2),
        metadataFailureLogger: @escaping (String) -> Void = { message in
            // 同步檔案 I/O 不放在 MainActor 上
            DispatchQueue.global(qos: .utility).async { LogFileManager.shared.writeToFile(message, level: "ERROR") }
        }
    ) {
        self.persistenceService = persistenceService
        self.metadataService = metadataService
        self.ytdlpService = ytdlpService
        self.notificationService = notificationService
        self.fileInspector = fileInspector
        self.defaults = defaults
        self.metadataRetryDelay = metadataRetryDelay
        self.metadataFailureLogger = metadataFailureLogger

        // 載入已儲存的任務
        tasks = persistenceService.loadTasks()

        // 監聽外部下載請求
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalDownloadRequest(_:)),
            name: .externalDownloadRequest,
            object: nil
        )
    }

    func resumePersistedTasksAfterUIActivation(sessionID: UUID) {
        uiSessions.removeAll { $0.id == sessionID }
        uiSessions.append(UISession(
            id: sessionID,
            onMediaSelectionNeeded: onMediaSelectionNeeded,
            onPlaylistSelectionNeeded: onPlaylistSelectionNeeded,
            onVideoOrPlaylistChoiceNeeded: onVideoOrPlaylistChoiceNeeded
        ))
        deliverUnresolvedRequests(to: sessionID)

        guard !didRecoverPersistedTasks else { return }
        didRecoverPersistedTasks = true

        var shouldStartQueue = false
        for task in tasks {
            switch task.status {
            case .downloading:
                task.status = .pending
                task.progress = 0
                shouldStartQueue = true
            case .pending:
                shouldStartQueue = true
            case .fetchingInfo:
                recoverFetchingInfoTask(task)
            case .waitingForMediaSelection:
                recoverWaitingForMediaSelectionTask(task)
            case .completed, .failed, .cancelled, .paused, .scheduled, .livestreaming, .postLive:
                break
            }
        }

        persistenceService.saveTasks(tasks)
        if shouldStartQueue {
            startDownloadQueue()
        }
    }

    func deactivateUI(sessionID: UUID) {
        let wasActive = activeUISessionID == sessionID
        uiSessions.removeAll { $0.id == sessionID }
        guard wasActive else { return }

        // 由 URL Scheme 開啟時，SwiftUI 會多開一個視窗再被 AppDelegate 關掉，
        // 要交還給仍開啟的視窗，否則之後的選擇請求沒有視窗會顯示
        let remaining = uiSessions.last
        onMediaSelectionNeeded = remaining?.onMediaSelectionNeeded
        onPlaylistSelectionNeeded = remaining?.onPlaylistSelectionNeeded
        onVideoOrPlaylistChoiceNeeded = remaining?.onVideoOrPlaylistChoiceNeeded
        if let remaining {
            deliverUnresolvedRequests(to: remaining.id)
        }
    }

    private func recoverFetchingInfoTask(_ task: DownloadTask) {
        if task.title == DownloadTask.playlistPlaceholderTitle,
           isValidYouTubeURL(task.url),
           YouTubeMetadataService.isPlaylistSync(url: task.url) {
            Task {
                await expandPlaylist(
                    placeholderTask: task,
                    urlString: task.url,
                    callbackScheme: task.callbackScheme,
                    requestId: task.requestId
                )
            }
            return
        }

        if task.title == "載入中..." {
            task.title = "重新載入中..."
        }
        Task {
            await fetchMetadataForTask(task)
        }
    }

    private func recoverWaitingForMediaSelectionTask(_ task: DownloadTask) {
        let subtitles = task.availableSubtitles ?? []
        let audioTracks = task.availableAudioTracks ?? []
        guard !subtitles.isEmpty || !audioTracks.isEmpty else {
            task.status = .fetchingInfo
            recoverFetchingInfoTask(task)
            return
        }

        registerMediaRequest(MediaSelectionRequest(
            tasks: [task],
            availableSubtitles: subtitles,
            availableAudioTracks: audioTracks,
            videoTitle: task.displayTitle
        ))
    }

    private func registerMediaRequest(_ request: MediaSelectionRequest) {
        guard !request.tasks.isEmpty,
              request.tasks.allSatisfy({ requestedTask in
                  tasks.contains { $0.id == requestedTask.id }
              }) else {
            return
        }
        unresolvedMediaRequests.append(request)
        deliver(request, using: onMediaSelectionNeeded)
    }

    private func registerPlaylistRequest(_ request: PlaylistSelectionRequest) {
        guard tasks.contains(where: { $0.id == request.placeholderTaskId }) else {
            return
        }
        unresolvedPlaylistRequests.append(request)
        deliver(request, using: onPlaylistSelectionNeeded)
    }

    private func registerVideoOrPlaylistRequest(_ request: VideoOrPlaylistChoiceRequest) {
        unresolvedVideoOrPlaylistRequests.append(request)
        deliver(request, using: onVideoOrPlaylistChoiceNeeded)
    }

    private func deliver<Request: Identifiable>(
        _ request: Request,
        using callback: ((Request) -> Void)?
    ) where Request.ID == UUID {
        guard let sessionID = activeUISessionID,
              let callback,
              deliveredRequestIDsBySession[sessionID, default: []].contains(request.id) == false else {
            return
        }
        deliveredRequestIDsBySession[sessionID, default: []].insert(request.id)
        callback(request)
    }

    private func deliverUnresolvedRequests(to sessionID: UUID) {
        guard activeUISessionID == sessionID else { return }
        for request in unresolvedMediaRequests {
            deliver(request, using: onMediaSelectionNeeded)
        }
        for request in unresolvedPlaylistRequests {
            deliver(request, using: onPlaylistSelectionNeeded)
        }
        for request in unresolvedVideoOrPlaylistRequests {
            deliver(request, using: onVideoOrPlaylistChoiceNeeded)
        }
    }

    private func removeUnresolvedRequests(referencing taskIDs: Set<UUID>) -> Bool {
        var shouldStartQueue = false
        unresolvedMediaRequests = unresolvedMediaRequests.compactMap { request in
            let remainingTasks = request.tasks.filter { !taskIDs.contains($0.id) }
            guard !remainingTasks.isEmpty else { return nil }
            guard remainingTasks.count != request.tasks.count else { return request }

            let remainingSubtitles = remainingTasks.flatMap { $0.availableSubtitles ?? [] }
            let subtitleIDs = Set(remainingSubtitles.map(\.id))
            let audioCodes = Set(remainingTasks.flatMap { $0.availableAudioTracks ?? [] }.map(\.languageCode))
            let needsSelection = remainingSubtitles.contains { SubtitleTrack.isSupportedLanguage($0.languageCode) }
                || audioCodes.filter(AudioTrack.isSupportedLanguage).count > 1
            guard needsSelection else {
                let newStatus: DownloadStatus = isAllPaused ? .paused : .pending
                for task in remainingTasks {
                    task.status = newStatus
                }
                shouldStartQueue = shouldStartQueue || newStatus == .pending
                return nil
            }

            return MediaSelectionRequest(
                id: request.id,
                tasks: remainingTasks,
                availableSubtitles: request.availableSubtitles.filter { subtitleIDs.contains($0.id) },
                availableAudioTracks: request.availableAudioTracks.filter { audioCodes.contains($0.languageCode) },
                videoTitle: request.videoTitle
            )
        }
        unresolvedPlaylistRequests.removeAll { request in
            taskIDs.contains(request.placeholderTaskId)
        }
        return shouldStartQueue
    }

    @objc private func handleExternalDownloadRequest(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let urlString = userInfo["url"] as? String else {
            return
        }

        let callbackScheme = userInfo["callback"] as? String
        let requestId = userInfo["request_id"] as? String

        // 建立下載任務，帶上 callback 和 request_id 資訊
        addURL(urlString, callbackScheme: callbackScheme, requestId: requestId)
    }

    /// 新增 URL 到下載佇列
    @discardableResult
    func addURL(_ urlString: String) -> URLValidationResult {
        return addURL(urlString, callbackScheme: nil, requestId: nil)
    }

    /// 新增 URL 到下載佇列（支援回調）
    /// - Parameters:
    ///   - urlString: YouTube URL
    ///   - callbackScheme: 下載完成後的回調 Scheme（可選）
    ///   - requestId: 請求識別碼，回調時原樣帶回（可選）
    @discardableResult
    func addURL(_ urlString: String, callbackScheme: String?, requestId: String?) -> URLValidationResult {
        // 基本格式檢查：必須是有效的 URL 格式，且不是 markdown 連結
        guard isValidURLFormat(urlString) else {
            TubifyLogger.download.error("無效的 URL 格式: \(urlString)")
            return .invalidFormat
        }

        // 檢查是否已存在
        if tasks.contains(where: { $0.url == urlString }) {
            TubifyLogger.download.info("URL 已在佇列中: \(urlString)")
            return .alreadyExists
        }

        // 播放清單偵測／展開與混合 URL 提示僅適用於 YouTube 網址；
        // 非 YouTube 網址一律走單一任務路徑，由 yt-dlp 自行處理清單。
        let isPlaylist = isValidYouTubeURL(urlString) && YouTubeMetadataService.isPlaylistSync(url: urlString)

        // 檢查是否同時包含影片 ID 和播放清單 ID（混合 URL）
        if isPlaylist, let components = URLComponents(string: urlString),
           components.queryItems?.contains(where: { $0.name == "v" && $0.value?.isEmpty == false }) == true {
            // 混合 URL：詢問使用者要下載影片還是播放清單
            let request = VideoOrPlaylistChoiceRequest(
                urlString: urlString,
                callbackScheme: callbackScheme,
                requestId: requestId
            )
            registerVideoOrPlaylistRequest(request)
            return .success
        }

        if isPlaylist {
            // 播放清單：先建立佔位任務，然後異步展開
            let task = DownloadTask(url: urlString, title: DownloadTask.playlistPlaceholderTitle)
            task.status = .fetchingInfo
            task.callbackScheme = callbackScheme
            task.requestId = requestId
            tasks.append(task)
            persistenceService.saveTasks(tasks)

            Task {
                await expandPlaylist(placeholderTask: task, urlString: urlString, callbackScheme: callbackScheme, requestId: requestId)
            }
        } else {
            // 單一影片：先同步建立任務並加入列表
            let task = DownloadTask(url: urlString)
            task.status = .fetchingInfo
            task.callbackScheme = callbackScheme
            task.requestId = requestId

            // 僅 YouTube 網址預取 ytimg 縮圖；extractVideoIdSync 的 11 碼樣式會誤命中
            // 非 YouTube 網址（如 Instagram）的路徑片段，故須閘控。
            if isValidYouTubeURL(urlString),
               let videoId = YouTubeMetadataService.extractVideoIdSync(from: urlString) {
                task.thumbnailURL = "https://i.ytimg.com/vi/\(videoId)/mqdefault.jpg"
            }

            tasks.append(task)
            persistenceService.saveTasks(tasks)

            // 異步獲取資訊（不阻塞新 URL 的加入）
            Task {
                await fetchMetadataForTask(task)
            }
        }

        return .success
    }

    /// 獲取 Cookies 參數
    private func getCookiesArguments() -> [String] {
        // 檢查設定的下載指令是否包含 Safari cookies
        if SafariCookiesService.shared.commandNeedsSafariCookies(downloadCommand) {
            // 嘗試導出 Cookies
            if let cookiesPath = SafariCookiesService.shared.exportSafariCookies() {
                TubifyLogger.download.info("使用導出的 Safari Cookies 進行元資料獲取")
                return ["--cookies", cookiesPath]
            }
        }
        return []
    }

    /// 獲取單一影片的元資料
    /// - Parameter statusOnFailure: 重試時傳入任務原本的狀態；metadata 抓取失敗時還原為該狀態而不排入佇列
    private func fetchMetadataForTask(_ task: DownloadTask, statusOnFailure: DownloadStatus? = nil) async {
        TubifyLogger.download.info("獲取影片元資料: \(task.url)")

        // cookies 只作為退路：影片資訊與媒體選項查詢都先不帶，遇到需登入的錯誤才帶 cookies 重試一次
        let cookiesArgs = getCookiesArguments()

        // 決定新任務的狀態：如果全部暫停中，新任務也設為暫停
        let newStatus: DownloadStatus = isAllPaused ? .paused : .pending
        // 區分「影片資訊就失敗」與「只有媒體選項失敗」：後者已有可信的標題，不可退回「無法獲取標題」
        var didFetchVideoInfo = false

        do {
            let videoInfo = try await fetchRetryingTransientFailure(stage: "影片資訊", task: task) {
                try await self.metadataService.fetchVideoInfo(url: task.url, cookiesArguments: cookiesArgs)
            }
            didFetchVideoInfo = true
            TubifyLogger.download.info("成功獲取影片資訊: \(videoInfo.title)")
            task.title = videoInfo.title
            task.thumbnailURL = videoInfo.thumbnail
            task.duration = videoInfo.duration
            if let liveStatus = videoInfo.liveStatus, DownloadConstants.liveRelatedStatuses.contains(liveStatus) {
                task.wasLive = true
            }

            // 檢查是否為尚未首播（首播排程中）：yt-dlp 以 --skip-download 抓取 metadata 時
            // 會成功回傳 JSON，若不攔截會落入 .pending 被排入佇列，下載時 yt-dlp 卡在 0% 無限等待。
            // 必須等首播播完才可下載，因此設為 .scheduled 且不加入佇列。
            if videoInfo.liveStatus == "is_upcoming" {
                TubifyLogger.download.info("偵測到尚未首播（首播排程中）: \(videoInfo.title)")
                task.status = .scheduled

                // 解析首播時間（release_timestamp 為 Unix 時間）
                if let releaseTimestamp = videoInfo.releaseTimestamp {
                    task.premiereDate = Date(timeIntervalSince1970: TimeInterval(releaseTimestamp))
                    TubifyLogger.download.info("首播時間: \(task.premiereDate!)")
                }

                persistenceService.saveTasks(tasks)
                return  // 不加入下載佇列
            }

            // 檢查是否正在首播串流
            if videoInfo.liveStatus == "is_live" {
                TubifyLogger.download.info("偵測到正在首播串流中: \(videoInfo.title)")
                task.status = .livestreaming

                // 計算預計播完時間
                if let releaseTimestamp = videoInfo.releaseTimestamp,
                   let duration = videoInfo.duration {
                    let endTimestamp = releaseTimestamp + duration
                    task.expectedEndTime = Date(timeIntervalSince1970: TimeInterval(endTimestamp))
                    TubifyLogger.download.info("預計播完時間: \(task.expectedEndTime!)")
                }

                persistenceService.saveTasks(tasks)
                return  // 不加入下載佇列
            }

            var mediaOptions: MediaOptions?

            // 檢查是否為直播剛結束、正在處理中
            if videoInfo.liveStatus == "post_live" {
                if !videoInfo.hasUsableMediaFormats {
                    do {
                        let fetchedOptions = try await metadataService.fetchMediaOptions(url: task.url, cookiesArguments: cookiesArgs)
                        guard YTDLPFormat.hasUsableMediaFormats(fetchedOptions.formats) else {
                            markTaskAsPostLive(task)
                            persistenceService.saveTasks(tasks)
                            return
                        }
                        mediaOptions = fetchedOptions
                    } catch {
                        handlePostLiveFormatLookupError(error, for: task)
                        persistenceService.saveTasks(tasks)
                        return
                    }
                }
            }

            // 獲取字幕和音軌資訊
            let resolvedMediaOptions: MediaOptions
            if let mediaOptions {
                resolvedMediaOptions = mediaOptions
            } else {
                resolvedMediaOptions = try await fetchRetryingTransientFailure(stage: "媒體選項", task: task) {
                    try await self.metadataService.fetchMediaOptions(url: task.url, cookiesArguments: cookiesArgs)
                }
            }
            task.needsMediaOptionsLookup = false

            // 過濾只保留支援的語言
            let filteredSubtitles = resolvedMediaOptions.subtitles.filter { SubtitleTrack.isSupportedLanguage($0.languageCode) }
            let filteredAudioTracks = resolvedMediaOptions.audioTracks.filter { AudioTrack.isSupportedLanguage($0.languageCode) }

            if !filteredSubtitles.isEmpty || filteredAudioTracks.count > 1 {
                // 有字幕或多個音軌，等待用戶選擇
                task.availableSubtitles = resolvedMediaOptions.subtitles
                task.availableAudioTracks = resolvedMediaOptions.audioTracks
                task.status = .waitingForMediaSelection
                persistenceService.saveTasks(tasks)

                // 通知 UI 顯示媒體選項選擇視窗
                let request = MediaSelectionRequest(
                    tasks: [task],
                    availableSubtitles: resolvedMediaOptions.subtitles,
                    availableAudioTracks: resolvedMediaOptions.audioTracks,
                    videoTitle: task.displayTitle
                )
                registerMediaRequest(request)
                return
            } else {
                task.status = newStatus
            }
        } catch {
            let errorMessage = error.localizedDescription
            TubifyLogger.download.error("獲取影片資訊失敗: \(errorMessage, privacy: .public)")

            // 檢查是否為首播影片
            if PremiereErrorParser.isPremiereError(errorMessage) {
                TubifyLogger.download.info("偵測到首播影片，嘗試從網頁獲取標題")

                // 嘗試從 YouTube 網頁直接獲取標題
                if let webTitle = await metadataService.fetchTitleFromWebpage(url: task.url) {
                    task.title = webTitle
                } else {
                    task.title = "無法獲取標題"
                }

                // 首播尚未開始時一律不排入佇列：首播開始後 yt-dlp 會改錄即時串流，進度停在 0%。
                // 「Premiere will begin shortly」沒有倒數時間，premiereDate 維持 nil（UI 顯示「尚未首播」）
                markTaskAsScheduledPremiere(task, errorMessage: errorMessage)
            } else if statusOnFailure == nil, didFetchVideoInfo || task.needsMediaOptionsLookup {
                // 標題可信（本次已取得，或先前已取得、這次是重查字幕清單）時不排入下載：
                // 直接下載會在使用者不知情下略過字幕與音軌選擇。首播類重試維持下方還原原狀態的行為
                task.status = .failed
                task.errorMessage = "無法取得字幕與音軌清單：\(errorMessage)"
                task.needsMediaOptionsLookup = true
            } else if let statusOnFailure {
                // 重試時無法確認首播是否已播完，維持原狀態，避免在串流仍進行時下載到片段
                task.status = statusOnFailure
                task.errorMessage = errorMessage
            } else {
                task.title = "無法獲取標題"
                task.status = newStatus
            }
        }

        persistenceService.saveTasks(tasks)
        startDownloadQueue()
    }

    /// 重設任務並重新查詢元資料。呼叫端負責持久化。
    private func restartMetadataFetch(_ task: DownloadTask, statusOnFailure: DownloadStatus? = nil) {
        task.status = .fetchingInfo
        task.progress = 0
        task.errorMessage = nil
        Task {
            await fetchMetadataForTask(task, statusOnFailure: statusOnFailure)
        }
    }

    /// 元資料查詢遇到暫時性失敗時，等待後重試一次。
    ///
    /// 走 DNS 改寫的 proxy（例如 NextDNS 擋 YouTube 廣告）時，查詢偶爾會失敗、下一次又成功。
    /// 以下失敗不重試：首播（錯誤本身就是答案）、需登入（媒體選項查詢已自行帶 cookies 重試過，
    /// 再重試會讓 cookies 多用一次）、找不到 yt-dlp。每次失敗都寫入檔案日誌，因為 os_log 會把錯誤內容遮成 <private>。
    private func fetchRetryingTransientFailure<T>(
        stage: String,
        task: DownloadTask,
        _ operation: () async throws -> T
    ) async throws -> T {
        let maxAttempts = 2
        for attempt in 1...maxAttempts {
            do {
                return try await operation()
            } catch {
                metadataFailureLogger(
                    "元資料查詢失敗 - TaskID: \(task.id.uuidString), 階段: \(stage), 第 \(attempt)/\(maxAttempts) 次, URL: \(task.url), Error: \(error.localizedDescription)"
                )
                guard attempt < maxAttempts, Self.isRetryableMetadataError(error) else { throw error }
                try? await Task.sleep(for: metadataRetryDelay)
            }
        }
        preconditionFailure("迴圈在最後一次嘗試必定 return 或 throw")
    }

    private static func isRetryableMetadataError(_ error: Error) -> Bool {
        if case MetadataError.ytdlpNotFound = error { return false }
        let message = error.localizedDescription
        return !PremiereErrorParser.isPremiereError(message)
            && !YTDLPService.indicatesLoginRequired(message: message)
    }

    private func markTaskAsScheduledPremiere(_ task: DownloadTask, errorMessage: String) {
        task.status = .scheduled
        task.wasLive = true
        task.premiereDate = PremiereErrorParser.parsePremiereDate(from: errorMessage)
        task.errorMessage = errorMessage
    }

    private func markTaskAsPostLive(_ task: DownloadTask, message: String = "直播回放仍在處理中，請稍後重試。") {
        TubifyLogger.download.info("偵測到直播處理中: \(task.title)")
        task.status = .postLive
        task.wasLive = true
        task.errorMessage = message
    }

    private func handlePostLiveFormatLookupError(_ error: Error, for task: DownloadTask) {
        let errorMessage = error.localizedDescription
        if YTDLPErrorClassification.classify(errorMessage) == .endedLive {
            markTaskAsPostLive(task)
        } else if PremiereErrorParser.isPremiereError(errorMessage) {
            // 播放清單逐支查媒體選項時，首播倒數中的影片會以錯誤而非 is_upcoming 回報
            markTaskAsScheduledPremiere(task, errorMessage: errorMessage)
        } else {
            task.status = .failed
            task.errorMessage = errorMessage
            notificationService.sendDownloadFailedNotification(title: task.displayTitle, error: errorMessage)
        }
    }

    /// 展開播放清單
    private func expandPlaylist(placeholderTask: DownloadTask, urlString: String, callbackScheme: String? = nil, requestId: String? = nil) async {
        // 獲取 cookies 參數（解決 Bot 驗證問題）
        let cookiesArgs = getCookiesArguments()

        // 注意：不使用 cookies 來獲取播放清單元資料（原因同 fetchMetadataForTask）

        // 決定新任務的狀態：如果全部暫停中，新任務也設為暫停
        let newStatus: DownloadStatus = isAllPaused ? .paused : .pending

        do {
            let (playlistTitle, videos) = try await metadataService.fetchPlaylistInfo(url: urlString, cookiesArguments: cookiesArgs)

            // 空播放清單：移除佔位任務
            guard !videos.isEmpty else {
                TubifyLogger.download.info("播放清單為空，移除佔位任務")
                tasks.removeAll { $0.id == placeholderTask.id }
                persistenceService.saveTasks(tasks)
                return
            }

            // 觸發選集 UI，讓使用者選擇要下載的影片
            let request = PlaylistSelectionRequest(
                playlistTitle: playlistTitle,
                videos: videos,
                placeholderTaskId: placeholderTask.id,
                callbackScheme: callbackScheme,
                requestId: requestId
            )
            registerPlaylistRequest(request)
            return
        } catch {
            TubifyLogger.download.error("處理播放清單失敗: \(error.localizedDescription)")

            // 播放清單獲取失敗，將佔位任務轉為可下載狀態
            placeholderTask.title = "播放清單（無法獲取詳細資訊）"
            placeholderTask.status = newStatus
        }

        persistenceService.saveTasks(tasks)
        startDownloadQueue()
    }

    /// 確認播放清單選集（由 UI 呼叫）
    func confirmPlaylistSelection(request: PlaylistSelectionRequest, selectedVideos: [VideoInfo]) {
        unresolvedPlaylistRequests.removeAll { $0.id == request.id }
        // 移除佔位任務
        tasks.removeAll { $0.id == request.placeholderTaskId }

        var newTasks: [DownloadTask] = []
        for video in selectedVideos {
            // 檢查是否已存在
            if tasks.contains(where: { $0.url == video.url }) {
                continue
            }

            let task = DownloadTask(
                url: video.url,
                title: video.title,
                thumbnailURL: video.thumbnail,
                status: .fetchingInfo,
                duration: video.duration,
                callbackScheme: request.callbackScheme,
                requestId: request.requestId
            )
            tasks.append(task)
            newTasks.append(task)
        }

        TubifyLogger.download.info("已新增播放清單中的 \(newTasks.count) 個影片（選取 \(selectedVideos.count)，共 \(request.videos.count) 個）")
        persistenceService.saveTasks(tasks)

        // 收集所有影片的字幕和音軌資訊
        Task {
            let cookiesArgs = getCookiesArguments()

            for task in newTasks {
                do {
                    let mediaOptions = try await metadataService.fetchMediaOptions(url: task.url, cookiesArguments: cookiesArgs)

                    // --flat-playlist 不含 duration 與 live_status，改用完整 metadata 回傳的值
                    if let duration = mediaOptions.duration {
                        task.duration = duration
                    }
                    if let liveStatus = mediaOptions.liveStatus, DownloadConstants.liveRelatedStatuses.contains(liveStatus) {
                        task.wasLive = true
                    }

                    // 尚未首播的影片必須等首播播完才可下載，設為 .scheduled 且不進佇列
                    if mediaOptions.liveStatus == "is_upcoming" {
                        TubifyLogger.download.info("播放清單中偵測到尚未首播: \(task.title)")
                        task.status = .scheduled
                        if let releaseTimestamp = mediaOptions.releaseTimestamp {
                            task.premiereDate = Date(timeIntervalSince1970: TimeInterval(releaseTimestamp))
                        }
                        continue
                    }

                    // 正在首播串流的影片此時下載只會得到片段，設為 .livestreaming 且不進佇列
                    if mediaOptions.liveStatus == "is_live" {
                        TubifyLogger.download.info("播放清單中偵測到正在首播串流中: \(task.title)")
                        task.status = .livestreaming
                        if let releaseTimestamp = mediaOptions.releaseTimestamp,
                           let duration = task.duration {
                            task.expectedEndTime = Date(timeIntervalSince1970: TimeInterval(releaseTimestamp + duration))
                        }
                        continue
                    }

                    if mediaOptions.liveStatus == "post_live" && !YTDLPFormat.hasUsableMediaFormats(mediaOptions.formats) {
                        markTaskAsPostLive(task)
                        continue
                    }
                    task.availableSubtitles = mediaOptions.subtitles
                    task.availableAudioTracks = mediaOptions.audioTracks
                } catch {
                    // metadata 抓取失敗：分類錯誤（直播已結束 → .postLive，首播倒數 → .scheduled，其餘 → .failed）
                    // 原本依賴 --flat-playlist 永遠為 nil 的 pair.video.liveStatus，實際從不觸發
                    handlePostLiveFormatLookupError(error, for: task)
                }
            }

            let newStatus: DownloadStatus = isAllPaused ? .paused : .pending
            let activeTaskIDs = Set(tasks.map(\.id))
            let readyTasks = newTasks.filter {
                $0.status == .fetchingInfo && activeTaskIDs.contains($0.id)
            }
            // 以 id 去重：同語言的上傳字幕與自動字幕需各自保留
            var seenSubtitleIDs: Set<String> = []
            let allSubtitles = readyTasks.flatMap { $0.availableSubtitles ?? [] }
                .filter { seenSubtitleIDs.insert($0.id).inserted }
            let allAudioCodes = Set(readyTasks.flatMap { $0.availableAudioTracks ?? [] }.map(\.languageCode))

            // 過濾只保留支援的語言
            let hasSupportedSubtitles = allSubtitles.contains { SubtitleTrack.isSupportedLanguage($0.languageCode) }
            let filteredAudioCodes = allAudioCodes.filter { AudioTrack.isSupportedLanguage($0) }

            if hasSupportedSubtitles || filteredAudioCodes.count > 1 {
                for task in readyTasks {
                    task.status = .waitingForMediaSelection
                }
                persistenceService.saveTasks(tasks)

                // 上傳字幕依名稱排序，自動字幕排在最後
                let mergedSubtitles = allSubtitles.sorted {
                    if $0.isAutomatic != $1.isAutomatic { return !$0.isAutomatic }
                    return $0.languageName.localizedCompare($1.languageName) == .orderedAscending
                }
                let mergedAudioTracks = allAudioCodes.map { AudioTrack(languageCode: $0) }
                    .sorted { $0.languageName.localizedCompare($1.languageName) == .orderedAscending }

                let mediaRequest = MediaSelectionRequest(
                    tasks: readyTasks,
                    availableSubtitles: mergedSubtitles,
                    availableAudioTracks: mergedAudioTracks,
                    videoTitle: nil
                )
                if !readyTasks.isEmpty {
                    registerMediaRequest(mediaRequest)
                }
            } else {
                for task in readyTasks {
                    task.status = newStatus
                }
                persistenceService.saveTasks(tasks)
                if !readyTasks.isEmpty {
                    startDownloadQueue()
                }
            }
        }
    }

    /// 確認影片或播放清單選擇（由 UI 呼叫）
    enum VideoOrPlaylistChoice {
        case video
        case playlist
        case cancel
    }

    func confirmVideoOrPlaylistChoice(request: VideoOrPlaylistChoiceRequest, choice: VideoOrPlaylistChoice) {
        unresolvedVideoOrPlaylistRequests.removeAll { $0.id == request.id }
        switch choice {
        case .video:
            // 去除播放清單相關參數，直接走單一影片流程
            let videoURL = stripPlaylistParameters(from: request.urlString)
            addURLAsSingleVideo(videoURL, callbackScheme: request.callbackScheme, requestId: request.requestId)
        case .playlist:
            // 走現有播放清單流程
            addURLAsPlaylist(request.urlString, callbackScheme: request.callbackScheme, requestId: request.requestId)
        case .cancel:
            break
        }
    }

    /// 去除 URL 中的播放清單相關參數
    private func stripPlaylistParameters(from urlString: String) -> String {
        guard var components = URLComponents(string: urlString) else { return urlString }
        let playlistParams: Set<String> = ["list", "index"]
        components.queryItems = components.queryItems?.filter { !playlistParams.contains($0.name) }
        if components.queryItems?.isEmpty == true {
            components.queryItems = nil
        }
        return components.url?.absoluteString ?? urlString
    }

    /// 以單一影片模式新增 URL（跳過混合 URL 檢測）
    private func addURLAsSingleVideo(_ urlString: String, callbackScheme: String?, requestId: String?) {
        // 檢查是否已存在
        guard !tasks.contains(where: { $0.url == urlString }) else { return }

        let task = DownloadTask(url: urlString)
        task.status = .fetchingInfo
        task.callbackScheme = callbackScheme
        task.requestId = requestId

        if let videoId = YouTubeMetadataService.extractVideoIdSync(from: urlString) {
            task.thumbnailURL = "https://i.ytimg.com/vi/\(videoId)/mqdefault.jpg"
        }

        tasks.append(task)
        persistenceService.saveTasks(tasks)

        Task {
            await fetchMetadataForTask(task)
        }
    }

    /// 以播放清單模式新增 URL（跳過混合 URL 檢測）
    private func addURLAsPlaylist(_ urlString: String, callbackScheme: String?, requestId: String?) {
        let task = DownloadTask(url: urlString, title: DownloadTask.playlistPlaceholderTitle)
        task.status = .fetchingInfo
        task.callbackScheme = callbackScheme
        task.requestId = requestId
        tasks.append(task)
        persistenceService.saveTasks(tasks)

        Task {
            await expandPlaylist(placeholderTask: task, urlString: urlString, callbackScheme: callbackScheme, requestId: requestId)
        }
    }

    /// 取消播放清單選集（由 UI 呼叫）
    func cancelPlaylistSelection(placeholderTaskId: UUID) {
        unresolvedPlaylistRequests.removeAll { $0.placeholderTaskId == placeholderTaskId }
        tasks.removeAll { $0.id == placeholderTaskId }
        persistenceService.saveTasks(tasks)
    }

    /// 確認媒體選項選擇（由 UI 呼叫）
    func confirmMediaSelection(for tasks: [DownloadTask], subtitleSelection: SubtitleSelection?, audioSelection: AudioSelection?) {
        let taskIDs = Set(tasks.map(\.id))
        unresolvedMediaRequests.removeAll { request in
            Set(request.tasks.map(\.id)).isSubset(of: taskIDs)
        }
        let newStatus: DownloadStatus = isAllPaused ? .paused : .pending
        let activeTaskIDs = Set(self.tasks.map(\.id))

        for task in tasks where activeTaskIDs.contains(task.id) {
            task.subtitleSelection = subtitleSelection?.restricted(to: task.availableSubtitles ?? [])

            let availableAudioCodes = Set((task.availableAudioTracks ?? []).map(\.languageCode))
            if let selectedAudioCode = audioSelection?.selectedLanguage,
               availableAudioCodes.contains(selectedAudioCode) {
                task.audioSelection = AudioSelection(selectedLanguage: selectedAudioCode)
            } else {
                task.audioSelection = nil
            }
            task.status = newStatus
        }

        persistenceService.saveTasks(self.tasks)
        startDownloadQueue()
    }

    /// 開始下載佇列
    func startDownloadQueue() {
        guard downloadTask == nil else { return }

        downloadTask = Task {
            await processQueue()
        }
    }

    /// 處理下載佇列
    private func processQueue() async {
        isDownloading = true

        while tasks.contains(where: { $0.status == .pending }) || !currentTasks.isEmpty {
            // 找出可以開始的任務數量
            let availableSlots = maxConcurrentDownloads - currentTasks.count

            TubifyLogger.download.debug("佇列狀態: maxConcurrent=\(self.maxConcurrentDownloads), currentTasks=\(self.currentTasks.count), availableSlots=\(availableSlots)")

            if availableSlots > 0 && !isAllPaused {
                // 取得待處理的任務
                // 排除前一次下載流程尚未結束的任務（例如暫停後立即恢復），等舊流程退出後才重新下載
                let pendingTasks = tasks
                    .filter { $0.status == .pending && !currentTasks.contains($0.id) }
                    .prefix(availableSlots)

                TubifyLogger.download.debug("準備啟動 \(pendingTasks.count) 個下載任務")

                var isFirstTask = true
                for task in pendingTasks {
                    // 啟動新任務前等待間隔（第一個任務不等，避免不必要的延遲）
                    if !isFirstTask {
                        TubifyLogger.download.debug("等待 \(DownloadConstants.preStartDelay) 秒後啟動下一個任務")
                        try? await Task.sleep(for: .seconds(DownloadConstants.preStartDelay))
                    }
                    isFirstTask = false

                    currentTasks.insert(task.id)
                    TubifyLogger.download.info("啟動並行下載: \(task.title) (目前進行中: \(self.currentTasks.count))")

                    // 啟動下載任務（不等待完成）
                    Task {
                        await self.downloadSingleTask(task)

                        // 下載完成後從 currentTasks 移除
                        _ = await MainActor.run {
                            self.currentTasks.remove(task.id)
                        }
                    }
                }
            }

            // 等待一段時間後再檢查
            try? await Task.sleep(for: .milliseconds(500))

            // 如果沒有正在下載的任務且沒有待處理的任務，退出循環
            if currentTasks.isEmpty && !tasks.contains(where: { $0.status == .pending }) {
                break
            }
        }

        isDownloading = false
        downloadTask = nil

        // 所有下載完成
        let completedCount = tasks.filter { $0.status == .completed }.count
        if completedCount > 0 {
            notificationService.sendAllDownloadsCompleteNotification(count: completedCount)
        }
    }

    /// 下載單一任務
    private func downloadSingleTask(_ task: DownloadTask) async {
        task.status = .downloading
        task.progress = 0

        // 下載與完成後的長度檢查共用同一份指令，避免下載途中設定被修改而誤判
        let commandTemplate = effectiveDownloadCommand(for: task.url)

        do {
            let outputPath = try await ytdlpService.download(
                taskId: task.id,
                url: task.url,
                commandTemplate: commandTemplate,
                outputDirectory: downloadFolder,
                subtitleSelection: task.subtitleSelection,
                audioSelection: task.audioSelection
            ) { [weak task] progress in
                Task { @MainActor in
                    task?.progress = progress
                }
            }

            // 首播／直播影片：比對實際長度，避免把串流片段當成完整影片
            let isIncomplete = await isIncompleteLiveDownload(task, outputPath: outputPath, commandTemplate: commandTemplate)
            // 完整性與清理權限分開判定：只有確定由此次下載產生的檔案才可移除
            let producedOutput = await ytdlpService.didProduceOutputFile(taskId: task.id)
            let canRemoveOutput = isIncomplete && producedOutput

            // 長度檢查期間任務可能已被取消、暫停或移除，不可覆蓋其狀態
            guard task.status == .downloading, tasks.contains(where: { $0.id == task.id }) else {
                persistenceService.saveTasks(tasks)
                return
            }

            if isIncomplete && !canRemoveOutput {
                // yt-dlp 沿用了既有的同名檔（其他影片、其他任務，或先前未能清除的片段），不可移除也不可視為完成
                TubifyLogger.download.error("輸出檔長度不足且非此次下載產生，保留檔案: \(outputPath)")
                let errorMsg = "下載資料夾中已有同名檔案，且長度明顯短於預期。請移除或重新命名該檔案後重試：\(outputPath)"
                task.status = .failed
                task.errorMessage = errorMsg
                notificationService.sendDownloadFailedNotification(title: task.displayTitle, error: errorMsg)
                persistenceService.saveTasks(tasks)
                return
            }

            if isIncomplete {
                // 移到垃圾桶，否則重試時 yt-dlp 可能因同名檔案已存在而略過下載
                do {
                    try fileInspector.trash(outputPath)
                } catch {
                    TubifyLogger.download.error("無法將不完整的檔案移到垃圾桶: \(outputPath)，\(error.localizedDescription)")
                }
                markTaskAsPostLive(task, message: "下載到的影片長度明顯短於預期，可能只錄到串流片段，請稍後重試。")
                persistenceService.saveTasks(tasks)
                return
            }

            // 如果標題獲取失敗，從 yt-dlp 的檔案名稱提取標題（只寫元資料標題，不覆蓋自訂名稱）
            let downloadedFileName = URL(fileURLWithPath: outputPath).deletingPathExtension().lastPathComponent
            if task.title == "無法獲取標題" || task.title.isEmpty, !downloadedFileName.isEmpty {
                task.title = downloadedFileName
            }

            // 有自訂名稱時，在送出通知與 callback 之前把最終檔案改名（R7）
            var finalPath = outputPath
            var ownsFinalFile = producedOutput
            if let customTitle = task.customTitle {
                do {
                    (finalPath, ownsFinalFile) = try renameOutputFiles(
                        at: outputPath,
                        owned: producedOutput,
                        to: customTitle,
                        subtitleSelection: task.subtitleSelection
                    )
                } catch {
                    // R11：任務仍然完成並使用 yt-dlp 的原始檔，清單改顯示實際檔名，避免名稱與檔案不符
                    TubifyLogger.download.error("下載完成後改名失敗，保留原始檔案: \(outputPath)，\(error.localizedDescription)")
                    task.customTitle = downloadedFileName
                }
            }

            task.status = .completed
            task.progress = 1.0
            task.outputPath = finalPath
            task.ownsOutputFile = ownsFinalFile
            task.completedAt = Date()

            // 發送通知
            notificationService.sendDownloadCompleteNotification(
                title: task.displayTitle,
                outputPath: finalPath
            )

            // 觸發回調（如果有設定）
            if let callbackScheme = task.callbackScheme {
                Task {
                    await CallbackService.shared.triggerCallback(
                        scheme: callbackScheme,
                        task: task,
                        filePath: finalPath
                    )
                }
            }

            // 檢查是否自動移除已完成的任務
            let autoRemove = defaults.object(forKey: AppSettingsKeys.autoRemoveCompleted) as? Bool
                ?? AppSettingsDefaults.autoRemoveCompleted
            if autoRemove {
                tasks.removeAll { $0.id == task.id }
            }
        } catch {
            let errorMsg = error.localizedDescription

            // 如果任務已經被暫停或取消，不要覆蓋狀態。
            // cancelled 一律由使用者操作造成，不是失敗；此時任務可能已被恢復成等待中，或已移除而狀態仍是下載中，不能只看狀態
            let wasCancelled = if case YTDLPError.cancelled = error { true } else { false }
            guard !wasCancelled, task.status != .paused, task.status != .cancelled else {
                persistenceService.saveTasks(tasks)
                return
            }

            // 檢查是否為首播影片
            if YTDLPErrorClassification.classify(errorMsg) == .endedLive {
                markTaskAsPostLive(task)
            } else if PremiereErrorParser.isPremiereError(errorMsg) {
                markTaskAsScheduledPremiere(task, errorMessage: errorMsg)
            } else {
                task.status = .failed
                task.errorMessage = errorMsg

                // 發送失敗通知
                notificationService.sendDownloadFailedNotification(
                    title: task.displayTitle,
                    error: errorMsg
                )
            }
        }

        // 儲存任務
        persistenceService.saveTasks(tasks)
    }

    /// 首播／直播影片下載後的實際長度是否明顯短於 metadata 的長度；無法判讀長度時視為完整
    private func isIncompleteLiveDownload(_ task: DownloadTask, outputPath: String, commandTemplate: String) async -> Bool {
        guard task.wasLive, let expectedDuration = task.duration, expectedDuration > 0 else {
            return false
        }

        // 自訂指令刻意截短輸出時，長度不足是預期結果
        guard !DownloadConstants.durationShorteningOptions.contains(where: commandTemplate.contains) else {
            return false
        }

        guard let actualDuration = await fileInspector.duration(outputPath) else {
            return false
        }

        let isIncomplete = actualDuration < Double(expectedDuration) * DownloadConstants.minimumCompleteDurationRatio
        if isIncomplete {
            TubifyLogger.download.error("下載長度不完整: \(task.title)，預期 \(expectedDuration) 秒，實際 \(Int(actualDuration)) 秒")
        }
        return isIncomplete
    }

    /// 取消任務
    func cancelTask(_ task: DownloadTask) {
        if task.status == .downloading {
            Task {
                await ytdlpService.cancel(taskId: task.id)
            }
        }

        task.status = .cancelled
        persistenceService.saveTasks(tasks)
    }

    /// 移除任務
    func removeTask(_ task: DownloadTask) async {
        if task.status == .downloading {
            await ytdlpService.cancel(taskId: task.id)
        }

        let shouldStartQueue = removeUnresolvedRequests(referencing: [task.id])
        tasks.removeAll { $0.id == task.id }
        persistenceService.saveTasks(tasks)
        if shouldStartQueue {
            startDownloadQueue()
        }
    }

    /// 重試任務
    func retryTask(_ task: DownloadTask) {
        // 首播（.scheduled）、首播串流中（.livestreaming）與直播處理中（.postLive）需重新抓取 metadata 再判斷：
        // 若首播已播完會轉為可下載，否則回到原狀態，避免直接排入佇列導致 yt-dlp 卡在 0%，
        // 或在串流仍進行時只錄到當下的一小段片段
        if task.status == .postLive || task.status == .scheduled || task.status == .livestreaming {
            let previousStatus = task.status
            task.wasLive = true
            restartMetadataFetch(task, statusOnFailure: previousStatus)
            persistenceService.saveTasks(tasks)
            return
        }

        // 字幕清單查詢失敗的任務要先重查，直接排入下載會在使用者不知情下略過字幕與音軌選擇
        if task.requiresMetadataRefetchOnRetry {
            restartMetadataFetch(task)
            persistenceService.saveTasks(tasks)
            return
        }

        task.status = .pending
        task.progress = 0
        task.errorMessage = nil
        persistenceService.saveTasks(tasks)
        startDownloadQueue()
    }

    /// 清除已完成的任務
    func clearCompletedTasks() {
        tasks.removeAll { $0.status == .completed }
        persistenceService.saveTasks(tasks)
    }

    /// 清除所有任務
    func clearAllTasks() async {
        // 取消所有進行中的下載
        let downloadingTasks = tasks.filter { $0.status == .downloading }
        for task in downloadingTasks {
            await ytdlpService.cancel(taskId: task.id)
        }

        tasks.removeAll()
        unresolvedMediaRequests.removeAll()
        unresolvedPlaylistRequests.removeAll()
        unresolvedVideoOrPlaylistRequests.removeAll()
        deliveredRequestIDsBySession.removeAll()
        persistenceService.clearTasks()
    }

    /// 暫停全部下載
    func pauseAll() async {
        isAllPaused = true

        // 暫停所有正在下載的任務
        for task in tasks where task.status == .downloading {
            await ytdlpService.cancel(taskId: task.id)
            task.status = .paused
        }

        // 將等待中的任務也設為暫停
        for task in tasks where task.status == .pending {
            task.status = .paused
        }

        persistenceService.saveTasks(tasks)
    }

    /// 繼續全部下載
    func resumeAll() {
        isAllPaused = false

        // 將所有暫停和失敗的任務設為等待中
        for task in tasks where task.status == .paused || task.status == .failed {
            if task.requiresMetadataRefetchOnRetry {
                restartMetadataFetch(task)
                continue
            }
            task.status = .pending
            task.progress = 0
            task.errorMessage = nil
        }

        persistenceService.saveTasks(tasks)
        startDownloadQueue()
    }

    /// 暫停單一任務
    func pauseTask(_ task: DownloadTask) async {
        if task.status == .downloading {
            await ytdlpService.cancel(taskId: task.id)
        }
        task.status = .paused
        persistenceService.saveTasks(tasks)
    }

    /// 繼續單一任務
    func resumeTask(_ task: DownloadTask) {
        // 如果全部暫停中，恢復單一任務時需要解除全部暫停狀態
        // 否則 processQueue 不會處理這個任務
        if isAllPaused {
            isAllPaused = false
        }
        
        task.status = .pending
        task.progress = 0  // 重置進度，因為需要重新下載
        persistenceService.saveTasks(tasks)
        startDownloadQueue()
    }

    /// 驗證 URL 格式是否有效
    private func isValidURLFormat(_ urlString: String) -> Bool {
        // 必須以 http:// 或 https:// 開頭
        guard urlString.hasPrefix("http://") || urlString.hasPrefix("https://") else {
            return false
        }

        // 必須是有效的 URL
        guard URL(string: urlString) != nil else {
            return false
        }

        // 拒絕 markdown 連結格式（如 [text](url) 或包含 ]( 的字串）
        if urlString.contains("](") || urlString.hasPrefix("[") {
            return false
        }

        return true
    }

    /// 依網址選擇下載指令模板：YouTube 網址沿用使用者可設定的 downloadCommand，
    /// 其他網址使用固定的通用指令 genericDownloadCommand。
    /// 設為 internal 以便測試透過 @testable import 直接呼叫。
    func effectiveDownloadCommand(for urlString: String) -> String {
        isValidYouTubeURL(urlString) ? downloadCommand : AppSettingsDefaults.genericDownloadCommand
    }

    /// 驗證 YouTube URL
    private func isValidYouTubeURL(_ urlString: String) -> Bool {
        let patterns = [
            #"youtube\.com/watch\?(.*&)?v="#,
            #"youtu\.be/"#,
            #"youtube\.com/playlist\?(.*&)?list="#,
            #"youtube\.com/shorts/"#
        ]

        return patterns.contains { pattern in
            urlString.range(of: pattern, options: .regularExpression) != nil
        }
    }

    /// 重新命名任務（R3、R7、R12）。
    /// 未完成的任務只更新名稱，不中斷下載，等下載完成時才改檔名；已完成的任務立即改磁碟上的檔案，
    /// 失敗時名稱、檔案與 outputPath 都維持原狀。不重新送出通知或 callback。
    ///
    /// 檔案操作刻意在 MainActor 上同步執行：同一資料夾內改名是即時的，APFS 上的複製是 clone；
    /// 若改成非同步，改名途中任務可能再被改名或完成，最終檔名與清單名稱會不一致。
    func renameTask(_ task: DownloadTask, to input: String) -> TaskRenameResult {
        guard task.isRenamable, let newName = task.renameCandidate(from: input) else {
            return .unchanged
        }

        guard task.status == .completed else {
            task.customTitle = newName
            persistenceService.saveTasks(tasks)
            return .renamed
        }

        guard let outputPath = task.outputPath else {
            return .failed(OutputFileRenamer.RenameError.sourceMissing(task.displayTitle).localizedDescription)
        }

        do {
            let (newPath, ownsNewFile) = try renameOutputFiles(
                at: outputPath,
                owned: task.isOutputFileOwned,
                to: newName,
                subtitleSelection: task.subtitleSelection
            )
            task.customTitle = newName
            task.outputPath = newPath
            task.ownsOutputFile = ownsNewFile
            persistenceService.saveTasks(tasks)
            return .renamed
        } catch {
            TubifyLogger.download.error("已完成任務改名失敗: \(outputPath)，\(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    /// 影片與任務所選語言的字幕一起改名；檔案不屬於本任務時改用複製（R8、R10、R12）。
    /// 回傳新路徑與它是否屬於本任務：複製出的新檔屬於本任務；新名稱就是原檔名時沒有複製，維持原本的記錄
    private func renameOutputFiles(
        at outputPath: String,
        owned: Bool,
        to name: String,
        subtitleSelection: SubtitleSelection?
    ) throws -> (path: String, owned: Bool) {
        let newPath = try OutputFileRenamer.apply(
            videoPath: outputPath,
            newName: name,
            subtitleLanguages: subtitleSelection?.allLanguages ?? [],
            mode: owned ? .move : .copy
        )
        return (newPath, newPath == outputPath ? owned : true)
    }

    /// 在 Finder 中顯示檔案
    func showInFinder(_ task: DownloadTask) {
        guard let path = task.outputPath else { return }
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: url.deletingLastPathComponent().path)
    }
}
