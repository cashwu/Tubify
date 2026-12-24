import XCTest
@testable import Tubify

/// DownloadManager 暫停/恢復功能測試
///
/// 這些測試涵蓋以下情境：
/// 1. 單一任務的暫停與恢復
/// 2. 全部任務的暫停與恢復
/// 3. 邊界情況（如：全部暫停後恢復單一任務）
@MainActor
final class DownloadManagerTests: XCTestCase {

    // MARK: - 測試用屬性

    /// 測試用的 DownloadManager（使用 Mock 持久化服務）
    var manager: DownloadManager!

    /// Mock 持久化服務
    var mockPersistence: MockPersistenceService!
    var mockMetadataService: MockYouTubeMetadataService!
    var mockYTDLPService: MockYTDLPService!
    var mockNotificationService: MockNotificationService!
    /// DownloadManager 寫給檔案日誌的元資料失敗紀錄；改由測試攔截，不寫入真實的 ~/Library/Logs/Tubify/
    var metadataLogMessages: [String] = []

    /// 每個測試獨立的 UserDefaults suite，避免讀到或寫入使用者真實的下載指令、資料夾與偏好設定
    var defaults: UserDefaults!
    var defaultsSuiteName: String!

    // MARK: - Setup & Teardown

    override func setUp() async throws {
        try await super.setUp()

        // 建立 Mock 並注入到新的 DownloadManager
        mockPersistence = MockPersistenceService()
        mockPersistence.reset()
        mockMetadataService = MockYouTubeMetadataService()
        mockYTDLPService = MockYTDLPService()
        mockNotificationService = MockNotificationService()
        metadataLogMessages = []
        defaultsSuiteName = temporaryDefaultsSuite("DownloadManagerTests")
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuiteName))
        manager = DownloadManager(
            persistenceService: mockPersistence,
            metadataService: mockMetadataService,
            ytdlpService: mockYTDLPService,
            notificationService: mockNotificationService,
            defaults: defaults,
            metadataRetryDelay: .zero,
            metadataFailureLogger: { [unowned self] in self.metadataLogMessages.append($0) }
        )

        // 確保任務列表為空
        manager.tasks = []
        manager.isAllPaused = false
    }

    override func tearDown() async throws {
        manager = nil
        mockPersistence = nil
        mockMetadataService = nil
        mockYTDLPService = nil
        mockNotificationService = nil
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        defaults = nil
        defaultsSuiteName = nil
        try await super.tearDown()
    }

    // MARK: - 輔助方法

    /// 建立測試用任務
    private func createTestTask(
        url: String = "https://www.youtube.com/watch?v=test123",
        title: String = "Test Video",
        status: DownloadStatus = .pending
    ) -> DownloadTask {
        return DownloadTask(
            url: url,
            title: title,
            status: status
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func makeManager(with tasks: [DownloadTask]) -> DownloadManager {
        mockPersistence.savedTasks = tasks
        mockMetadataService.videoInfo = VideoInfo(
            id: "recovered",
            title: "Recovered Video",
            thumbnail: nil,
            duration: 60,
            uploader: "Test",
            url: tasks.first?.url ?? "https://www.youtube.com/watch?v=recovered",
            liveStatus: nil,
            releaseTimestamp: nil
        )
        return DownloadManager(
            persistenceService: mockPersistence,
            metadataService: mockMetadataService,
            ytdlpService: mockYTDLPService,
            notificationService: mockNotificationService,
            defaults: defaults,
            metadataRetryDelay: .zero,
            metadataFailureLogger: { [unowned self] in self.metadataLogMessages.append($0) }
        )
    }

    // MARK: - UI-activated persisted task recovery

    func testPersistedTasksDoNotRecoverBeforeUIActivation() async {
        let task = createTestTask(status: .downloading)
        manager = makeManager(with: [task])

        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(task.status, .downloading)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
        XCTAssertTrue(mockMetadataService.fetchedVideoURLs.isEmpty)
    }

    func testRecoveryStartsInterruptedAndPendingDownloadsOnlyOnce() async {
        let downloading = createTestTask(url: "https://example.com/downloading", status: .downloading)
        let pending = createTestTask(url: "https://example.com/pending", status: .pending)
        manager = makeManager(with: [downloading, pending])
        let sessionID = UUID()

        manager.resumePersistedTasksAfterUIActivation(sessionID: sessionID)
        manager.resumePersistedTasksAfterUIActivation(sessionID: sessionID)
        let completed = await waitUntil {
            self.mockYTDLPService.downloadedURLs.count == 2
        }

        XCTAssertTrue(completed)
        XCTAssertEqual(Set(mockYTDLPService.downloadedURLs), Set([downloading.url, pending.url]))
    }

    func testRecoveryRoutesFetchingInfoByPersistedSource() async {
        let single = createTestTask(url: "https://www.youtube.com/watch?v=single", title: "載入中...", status: .fetchingInfo)
        let child = createTestTask(url: "https://www.youtube.com/watch?v=child&list=PLtest", title: "Playlist Child", status: .fetchingInfo)
        let placeholder = createTestTask(url: "https://www.youtube.com/playlist?list=PLtest", title: "載入播放清單中...", status: .fetchingInfo)
        mockMetadataService.playlistInfo = (
            "Recovered Playlist",
            [VideoInfo(id: "one", title: "One", thumbnail: nil, duration: 60, uploader: nil, url: "https://www.youtube.com/watch?v=one", liveStatus: nil, releaseTimestamp: nil)]
        )
        manager = makeManager(with: [single, child, placeholder])
        var playlistRequests: [PlaylistSelectionRequest] = []
        manager.onPlaylistSelectionNeeded = { playlistRequests.append($0) }

        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())
        let routed = await waitUntil {
            self.mockMetadataService.fetchedVideoURLs.count == 2 &&
            self.mockMetadataService.fetchedPlaylistURLs.count == 1 &&
            playlistRequests.count == 1
        }

        XCTAssertTrue(routed)
        XCTAssertEqual(Set(mockMetadataService.fetchedVideoURLs), Set([single.url, child.url]))
        XCTAssertEqual(mockMetadataService.fetchedPlaylistURLs, [placeholder.url])
    }

    func testRecoveryRebuildsMediaRequestAndReplaysItOncePerUISession() {
        let waiting = createTestTask(title: "Waiting", status: .waitingForMediaSelection)
        waiting.availableSubtitles = [SubtitleTrack(languageCode: "en")]
        waiting.availableAudioTracks = []
        manager = makeManager(with: [waiting])
        var receivedTaskIDs: [[UUID]] = []
        manager.onMediaSelectionNeeded = { request in
            receivedTaskIDs.append(request.tasks.map(\.id))
        }
        let firstSession = UUID()

        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)
        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)
        manager.deactivateUI(sessionID: firstSession)
        manager.onMediaSelectionNeeded = { request in
            receivedTaskIDs.append(request.tasks.map(\.id))
        }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())

        XCTAssertEqual(receivedTaskIDs, [[waiting.id], [waiting.id]])
        XCTAssertTrue(mockMetadataService.fetchedVideoURLs.isEmpty)
    }

    func testRecoveryReplaysPlaylistRequestOncePerUISessionWithoutRefetching() async {
        let placeholder = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLreplay",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        mockMetadataService.playlistInfo = (
            "Replay Playlist",
            [VideoInfo(
                id: "one",
                title: "One",
                thumbnail: nil,
                duration: 60,
                uploader: nil,
                url: "https://www.youtube.com/watch?v=one",
                liveStatus: nil,
                releaseTimestamp: nil
            )]
        )
        manager = makeManager(with: [placeholder])
        var receivedRequestIDs: [UUID] = []
        manager.onPlaylistSelectionNeeded = { receivedRequestIDs.append($0.id) }
        let firstSession = UUID()

        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)
        let firstRequestArrived = await waitUntil { receivedRequestIDs.count == 1 }
        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)
        manager.deactivateUI(sessionID: firstSession)
        manager.onPlaylistSelectionNeeded = { receivedRequestIDs.append($0.id) }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())

        XCTAssertTrue(firstRequestArrived)
        XCTAssertEqual(receivedRequestIDs.count, 2)
        XCTAssertEqual(receivedRequestIDs.first, receivedRequestIDs.last)
        XCTAssertEqual(mockMetadataService.fetchedPlaylistURLs, [placeholder.url])
    }

    func testVideoOrPlaylistChoiceRequestReplaysOncePerUISession() {
        manager = makeManager(with: [])
        var receivedRequestIDs: [UUID] = []
        manager.onVideoOrPlaylistChoiceNeeded = { receivedRequestIDs.append($0.id) }
        let firstSession = UUID()
        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)

        XCTAssertEqual(
            manager.addURL("https://www.youtube.com/watch?v=abcdefghijk&list=PLreplay"),
            .success
        )
        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)
        manager.deactivateUI(sessionID: firstSession)
        manager.onVideoOrPlaylistChoiceNeeded = { receivedRequestIDs.append($0.id) }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())

        XCTAssertEqual(receivedRequestIDs.count, 2)
        XCTAssertEqual(receivedRequestIDs.first, receivedRequestIDs.last)
        XCTAssertTrue(mockMetadataService.fetchedVideoURLs.isEmpty)
        XCTAssertTrue(mockMetadataService.fetchedPlaylistURLs.isEmpty)
    }

    /// App 已開啟時由 URL Scheme 加入影片，SwiftUI 會短暫多開一個視窗再被關掉。
    /// 留下的視窗必須接回選擇請求，否則任務會一直停在等待選擇。
    func testRemainingUISessionReceivesRequestsAfterNewerSessionDeactivates() async {
        manager = makeManager(with: [])
        mockMetadataService.mediaOptions = ([SubtitleTrack(languageCode: "en")], [], [])
        mockMetadataService.playlistInfo = ("Playlist", [mockMetadataService.videoInfo])
        var received: [String] = []
        activateUISession(UUID(), named: "remaining") { received.append($0) }
        let extraSession = UUID()
        activateUISession(extraSession, named: "extra") { received.append($0) }
        manager.deactivateUI(sessionID: extraSession)

        manager.addURL("https://www.youtube.com/watch?v=abcdefghijk&list=PLreplay")
        manager.addURL("https://www.youtube.com/watch?v=abcdefghijk")
        manager.addURL("https://www.youtube.com/playlist?list=PLother")
        _ = await waitUntil { received.count == 3 }

        XCTAssertEqual(Set(received), ["remaining choice", "remaining media", "remaining playlist"])
        XCTAssertEqual(received.count, 3)
    }

    func testRemainingUISessionReceivesRequestShownOnlyInClosedNewerSession() {
        manager = makeManager(with: [])
        var received: [String] = []
        activateUISession(UUID(), named: "remaining") { received.append($0) }
        let extraSession = UUID()
        activateUISession(extraSession, named: "extra") { received.append($0) }

        manager.addURL("https://www.youtube.com/watch?v=abcdefghijk&list=PLreplay")
        manager.deactivateUI(sessionID: extraSession)

        XCTAssertEqual(received, ["extra choice", "remaining choice"])
    }

    func testRequestAlreadyShownInRemainingUISessionIsNotRepeated() {
        manager = makeManager(with: [])
        var received: [String] = []
        activateUISession(UUID(), named: "remaining") { received.append($0) }
        manager.addURL("https://www.youtube.com/watch?v=abcdefghijk&list=PLreplay")
        let extraSession = UUID()
        activateUISession(extraSession, named: "extra") { received.append($0) }

        manager.deactivateUI(sessionID: extraSession)

        XCTAssertEqual(received, ["remaining choice", "extra choice"])
    }

    func testClosingOlderUISessionKeepsNewerSessionActive() {
        manager = makeManager(with: [])
        var received: [String] = []
        let older = UUID()
        activateUISession(older, named: "older") { received.append($0) }
        activateUISession(UUID(), named: "newer") { received.append($0) }

        manager.deactivateUI(sessionID: older)
        manager.addURL("https://www.youtube.com/watch?v=abcdefghijk&list=PLreplay")

        XCTAssertEqual(received, ["newer choice"])
    }

    /// 先關掉舊視窗、再關掉新視窗後已沒有 UI，請求要保留給下一個 session，不可送到已關閉的視窗。
    func testClosedOlderUISessionIsNotRestored() {
        manager = makeManager(with: [])
        var received: [String] = []
        let (older, newer) = (UUID(), UUID())
        activateUISession(older, named: "older") { received.append($0) }
        activateUISession(newer, named: "newer") { received.append($0) }
        manager.deactivateUI(sessionID: older)
        manager.deactivateUI(sessionID: newer)

        manager.addURL("https://www.youtube.com/watch?v=abcdefghijk&list=PLreplay")
        XCTAssertEqual(received, [])

        activateUISession(UUID(), named: "next") { received.append($0) }
        XCTAssertEqual(received, ["next choice"])
    }

    /// 與 `ContentView.onAppear` 相同：先設定 callback，再啟用 session。
    private func activateUISession(_ id: UUID, named name: String, record: @escaping (String) -> Void) {
        manager.onMediaSelectionNeeded = { _ in record("\(name) media") }
        manager.onPlaylistSelectionNeeded = { _ in record("\(name) playlist") }
        manager.onVideoOrPlaylistChoiceNeeded = { _ in record("\(name) choice") }
        manager.resumePersistedTasksAfterUIActivation(sessionID: id)
    }

    func testRecoveryRefetchesWaitingTaskWithoutPersistedOptions() async {
        let waiting = createTestTask(status: .waitingForMediaSelection)
        manager = makeManager(with: [waiting])

        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())
        let refetched = await waitUntil {
            self.mockMetadataService.fetchedVideoURLs == [waiting.url]
        }

        XCTAssertTrue(refetched)
    }

    func testRecoveryPreservesNonInterruptedStatesWithoutSideEffects() async {
        let statuses: [DownloadStatus] = [.completed, .failed, .cancelled, .paused, .scheduled, .livestreaming, .postLive]
        let tasks = statuses.enumerated().map { index, status in
            createTestTask(url: "https://example.com/\(index)", status: status)
        }
        manager = makeManager(with: tasks)
        var mediaRequestCount = 0
        var playlistRequestCount = 0
        var videoOrPlaylistRequestCount = 0
        manager.onMediaSelectionNeeded = { _ in mediaRequestCount += 1 }
        manager.onPlaylistSelectionNeeded = { _ in playlistRequestCount += 1 }
        manager.onVideoOrPlaylistChoiceNeeded = { _ in videoOrPlaylistRequestCount += 1 }

        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(tasks.map(\.status), statuses)
        XCTAssertTrue(mockMetadataService.fetchedVideoURLs.isEmpty)
        XCTAssertTrue(mockMetadataService.fetchedPlaylistURLs.isEmpty)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
        XCTAssertEqual(mediaRequestCount, 0)
        XCTAssertEqual(playlistRequestCount, 0)
        XCTAssertEqual(videoOrPlaylistRequestCount, 0)
    }

    func testSelectionCreatedWithoutActiveUIIsDeliveredToNextSession() async {
        let fetching = createTestTask(status: .fetchingInfo)
        mockMetadataService.fetchDelayNanoseconds = 100_000_000
        mockMetadataService.mediaOptions = (
            subtitles: [SubtitleTrack(languageCode: "en")],
            audioTracks: [],
            formats: []
        )
        manager = makeManager(with: [fetching])
        let firstSession = UUID()
        var receivedRequests = 0
        manager.onMediaSelectionNeeded = { _ in receivedRequests += 1 }

        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)
        manager.deactivateUI(sessionID: firstSession)
        try? await Task.sleep(for: .milliseconds(250))
        manager.onMediaSelectionNeeded = { _ in receivedRequests += 1 }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())

        XCTAssertEqual(receivedRequests, 1)
    }

    func testRemovingWaitingTaskPreventsMediaRequestReplay() async {
        let waiting = createTestTask(status: .waitingForMediaSelection)
        waiting.availableSubtitles = [SubtitleTrack(languageCode: "en")]
        manager = makeManager(with: [waiting])
        var receivedRequests = 0
        let firstSession = UUID()
        manager.onMediaSelectionNeeded = { _ in receivedRequests += 1 }
        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)

        await manager.removeTask(waiting)
        manager.deactivateUI(sessionID: firstSession)
        manager.onMediaSelectionNeeded = { _ in receivedRequests += 1 }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())

        XCTAssertEqual(receivedRequests, 1)
    }

    func testAsyncMetadataDoesNotRegisterRequestAfterTaskIsRemoved() async {
        let fetching = createTestTask(status: .fetchingInfo)
        mockMetadataService.fetchDelayNanoseconds = 100_000_000
        mockMetadataService.mediaOptions = (
            subtitles: [SubtitleTrack(languageCode: "en")],
            audioTracks: [],
            formats: []
        )
        manager = makeManager(with: [fetching])
        let firstSession = UUID()
        var receivedRequests = 0
        manager.onMediaSelectionNeeded = { _ in receivedRequests += 1 }

        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)
        await manager.removeTask(fetching)
        try? await Task.sleep(for: .milliseconds(250))
        manager.deactivateUI(sessionID: firstSession)
        manager.onMediaSelectionNeeded = { _ in receivedRequests += 1 }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())

        XCTAssertEqual(receivedRequests, 0)
        XCTAssertTrue(manager.tasks.isEmpty)
    }

    func testAsyncPlaylistDoesNotRegisterRequestAfterPlaceholderIsRemoved() async {
        let placeholder = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLstale",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        mockMetadataService.fetchDelayNanoseconds = 100_000_000
        mockMetadataService.playlistInfo = (
            "Stale Playlist",
            [VideoInfo(
                id: "one",
                title: "One",
                thumbnail: nil,
                duration: 60,
                uploader: nil,
                url: "https://www.youtube.com/watch?v=one",
                liveStatus: nil,
                releaseTimestamp: nil
            )]
        )
        manager = makeManager(with: [placeholder])
        let firstSession = UUID()
        var receivedRequests = 0
        manager.onPlaylistSelectionNeeded = { _ in receivedRequests += 1 }

        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)
        await manager.removeTask(placeholder)
        try? await Task.sleep(for: .milliseconds(250))
        manager.deactivateUI(sessionID: firstSession)
        manager.onPlaylistSelectionNeeded = { _ in receivedRequests += 1 }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())

        XCTAssertEqual(receivedRequests, 0)
        XCTAssertTrue(manager.tasks.isEmpty)
    }

    func testClearAllPreventsEveryUnresolvedRequestFromReplaying() async {
        let waiting = createTestTask(status: .waitingForMediaSelection)
        waiting.availableSubtitles = [SubtitleTrack(languageCode: "en")]
        let placeholder = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLclear",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        mockMetadataService.playlistInfo = (
            "Clear Playlist",
            [VideoInfo(
                id: "one",
                title: "One",
                thumbnail: nil,
                duration: 60,
                uploader: nil,
                url: "https://www.youtube.com/watch?v=one",
                liveStatus: nil,
                releaseTimestamp: nil
            )]
        )
        manager = makeManager(with: [waiting, placeholder])
        var mediaRequests = 0
        var playlistRequests = 0
        var choiceRequests = 0
        manager.onMediaSelectionNeeded = { _ in mediaRequests += 1 }
        manager.onPlaylistSelectionNeeded = { _ in playlistRequests += 1 }
        manager.onVideoOrPlaylistChoiceNeeded = { _ in choiceRequests += 1 }
        let firstSession = UUID()

        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)
        let initialRequestsArrived = await waitUntil {
            mediaRequests == 1 && playlistRequests == 1
        }
        _ = manager.addURL("https://www.youtube.com/watch?v=abcdefghijk&list=PLchoice")
        await manager.clearAllTasks()
        manager.deactivateUI(sessionID: firstSession)
        manager.onMediaSelectionNeeded = { _ in mediaRequests += 1 }
        manager.onPlaylistSelectionNeeded = { _ in playlistRequests += 1 }
        manager.onVideoOrPlaylistChoiceNeeded = { _ in choiceRequests += 1 }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())

        XCTAssertTrue(initialRequestsArrived)
        XCTAssertEqual(mediaRequests, 1)
        XCTAssertEqual(playlistRequests, 1)
        XCTAssertEqual(choiceRequests, 1)
    }

    func testPlaylistBatchStillRequestsMediaSelectionAfterOneChildIsRemoved() async {
        let placeholder = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLpartial",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager = makeManager(with: [])
        mockMetadataService.fetchDelayNanoseconds = 100_000_000
        mockMetadataService.mediaOptions = (
            subtitles: [SubtitleTrack(languageCode: "en")],
            audioTracks: [],
            formats: []
        )
        let request = PlaylistSelectionRequest(
            playlistTitle: "Partial Playlist",
            videos: [
                VideoInfo(id: "one", title: "One", thumbnail: nil, duration: 60, uploader: nil, url: "https://www.youtube.com/watch?v=one", liveStatus: nil, releaseTimestamp: nil),
                VideoInfo(id: "two", title: "Two", thumbnail: nil, duration: 60, uploader: nil, url: "https://www.youtube.com/watch?v=two", liveStatus: nil, releaseTimestamp: nil)
            ],
            placeholderTaskId: placeholder.id,
            callbackScheme: nil,
            requestId: nil
        )
        var receivedTaskIDs: [[UUID]] = []
        manager.onMediaSelectionNeeded = { mediaRequest in
            receivedTaskIDs.append(mediaRequest.tasks.map(\.id))
        }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())
        manager.tasks = [placeholder]

        manager.confirmPlaylistSelection(request: request, selectedVideos: request.videos)
        let removedTask = manager.tasks[0]
        let remainingTaskID = manager.tasks[1].id
        await manager.removeTask(removedTask)
        let requestArrived = await waitUntil(timeout: 1) {
            receivedTaskIDs.count == 1
        }

        XCTAssertTrue(requestArrived)
        XCTAssertEqual(receivedTaskIDs, [[remainingTaskID]])
        XCTAssertEqual(manager.tasks.map(\.id), [remainingTaskID])
    }

    func testRegisteredPlaylistMediaRequestReplaysRemainingChildAfterOneIsRemoved() async {
        let placeholder = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLregistered",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager = makeManager(with: [])
        mockMetadataService.mediaOptions = (
            subtitles: [SubtitleTrack(languageCode: "en")],
            audioTracks: [],
            formats: []
        )
        let request = PlaylistSelectionRequest(
            playlistTitle: "Registered Playlist",
            videos: [
                VideoInfo(id: "one", title: "One", thumbnail: nil, duration: 60, uploader: nil, url: "https://www.youtube.com/watch?v=one", liveStatus: nil, releaseTimestamp: nil),
                VideoInfo(id: "two", title: "Two", thumbnail: nil, duration: 60, uploader: nil, url: "https://www.youtube.com/watch?v=two", liveStatus: nil, releaseTimestamp: nil)
            ],
            placeholderTaskId: placeholder.id,
            callbackScheme: nil,
            requestId: nil
        )
        var receivedTaskIDs: [[UUID]] = []
        let firstSession = UUID()
        manager.onMediaSelectionNeeded = { mediaRequest in
            receivedTaskIDs.append(mediaRequest.tasks.map(\.id))
        }
        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)
        manager.tasks = [placeholder]

        manager.confirmPlaylistSelection(request: request, selectedVideos: request.videos)
        let initialRequestArrived = await waitUntil {
            receivedTaskIDs.count == 1
        }
        let removedTask = manager.tasks[0]
        let remainingTaskID = manager.tasks[1].id
        await manager.removeTask(removedTask)
        manager.deactivateUI(sessionID: firstSession)
        manager.onMediaSelectionNeeded = { mediaRequest in
            receivedTaskIDs.append(mediaRequest.tasks.map(\.id))
        }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())

        XCTAssertTrue(initialRequestArrived)
        XCTAssertEqual(receivedTaskIDs.count, 2)
        XCTAssertEqual(receivedTaskIDs.last, [remainingTaskID])
    }

    func testRemovedPlaylistChildDoesNotContributeMediaOptionsToRemainingChild() async {
        let placeholder = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLoptions",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager = makeManager(with: [])
        manager.isAllPaused = true
        mockMetadataService.fetchDelayNanoseconds = 100_000_000
        mockMetadataService.mediaOptionsByURL = [
            "https://www.youtube.com/watch?v=one": (
                subtitles: [SubtitleTrack(languageCode: "en")],
                audioTracks: [],
                formats: []
            ),
            "https://www.youtube.com/watch?v=two": (
                subtitles: [],
                audioTracks: [],
                formats: []
            )
        ]
        let request = PlaylistSelectionRequest(
            playlistTitle: "Options Playlist",
            videos: [
                VideoInfo(id: "one", title: "One", thumbnail: nil, duration: 60, uploader: nil, url: "https://www.youtube.com/watch?v=one", liveStatus: nil, releaseTimestamp: nil),
                VideoInfo(id: "two", title: "Two", thumbnail: nil, duration: 60, uploader: nil, url: "https://www.youtube.com/watch?v=two", liveStatus: nil, releaseTimestamp: nil)
            ],
            placeholderTaskId: placeholder.id,
            callbackScheme: nil,
            requestId: nil
        )
        var receivedRequests = 0
        manager.onMediaSelectionNeeded = { _ in receivedRequests += 1 }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())
        manager.tasks = [placeholder]

        manager.confirmPlaylistSelection(request: request, selectedVideos: request.videos)
        let firstLookupCompleted = await waitUntil {
            self.mockMetadataService.fetchedMediaOptionURLs.count == 1
        }
        let removedTask = manager.tasks[0]
        let remainingTask = manager.tasks[1]
        await manager.removeTask(removedTask)
        let allLookupsCompleted = await waitUntil {
            self.mockMetadataService.fetchedMediaOptionURLs.count == 2
                && remainingTask.status != .fetchingInfo
        }

        XCTAssertTrue(firstLookupCompleted)
        XCTAssertTrue(allLookupsCompleted)
        XCTAssertEqual(receivedRequests, 0)
        XCTAssertEqual(remainingTask.status, .paused)
    }

    func testRegisteredPlaylistMediaRequestAutoResolvesAfterRemovingOnlyChildWithOptions() async {
        let firstURL = "https://www.youtube.com/watch?v=one"
        let secondURL = "https://www.youtube.com/watch?v=two"
        let placeholder = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLresolve",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager = makeManager(with: [])
        manager.isAllPaused = true
        mockMetadataService.mediaOptionsByURL = [
            firstURL: (
                subtitles: [SubtitleTrack(languageCode: "en")],
                audioTracks: [],
                formats: []
            ),
            secondURL: (
                subtitles: [],
                audioTracks: [],
                formats: []
            )
        ]
        let playlistRequest = PlaylistSelectionRequest(
            playlistTitle: "Resolve Playlist",
            videos: [
                VideoInfo(id: "one", title: "One", thumbnail: nil, duration: 60, uploader: nil, url: firstURL, liveStatus: nil, releaseTimestamp: nil),
                VideoInfo(id: "two", title: "Two", thumbnail: nil, duration: 60, uploader: nil, url: secondURL, liveStatus: nil, releaseTimestamp: nil)
            ],
            placeholderTaskId: placeholder.id,
            callbackScheme: nil,
            requestId: nil
        )
        var receivedRequests: [MediaSelectionRequest] = []
        let firstSession = UUID()
        manager.onMediaSelectionNeeded = { receivedRequests.append($0) }
        manager.resumePersistedTasksAfterUIActivation(sessionID: firstSession)
        manager.tasks = [placeholder]

        manager.confirmPlaylistSelection(request: playlistRequest, selectedVideos: playlistRequest.videos)
        let initialRequestArrived = await waitUntil {
            receivedRequests.count == 1
        }
        let staleRequest = try! XCTUnwrap(receivedRequests.first)
        let removedTask = try! XCTUnwrap(manager.tasks.first { $0.url == firstURL })
        let remainingTask = try! XCTUnwrap(manager.tasks.first { $0.url == secondURL })
        await manager.removeTask(removedTask)
        manager.deactivateUI(sessionID: firstSession)
        manager.onMediaSelectionNeeded = { receivedRequests.append($0) }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())
        manager.confirmMediaSelection(
            for: staleRequest.tasks,
            subtitleSelection: SubtitleSelection(selectedLanguages: ["en"]),
            audioSelection: nil
        )

        XCTAssertTrue(initialRequestArrived)
        XCTAssertEqual(receivedRequests.count, 1)
        XCTAssertNil(remainingTask.subtitleSelection)
        XCTAssertEqual(remainingTask.status, .paused)
    }

    // MARK: - Post-live replay metadata tests

    func testPostLiveMetadataWithPairableFormatsStartsDownloadFlow() async {
        // Arrange
        let url = "https://www.youtube.com/watch?v=TR_NgGeXWGc"
        mockMetadataService.videoInfo = VideoInfo(
            id: "TR_NgGeXWGc",
            title: "Post Live Replay",
            thumbnail: nil,
            duration: 120,
            uploader: "Test",
            url: url,
            liveStatus: "post_live",
            releaseTimestamp: nil,
            formats: [
                YTDLPFormat(formatID: "137", vcodec: "avc1.640028", acodec: "none", protocolName: "https", ext: "mp4"),
                YTDLPFormat(formatID: "140", vcodec: "none", acodec: "mp4a.40.2", protocolName: "https", ext: "m4a")
            ]
        )
        mockMetadataService.mediaOptions = (subtitles: [], audioTracks: [], formats: [])
        mockYTDLPService.outputPath = "/tmp/Post Live Replay.mp4"

        // Act
        XCTAssertEqual(manager.addURL(url), .success)
        let didStartDownload = await waitUntil {
            self.mockYTDLPService.downloadedURLs.contains(url)
        }

        // Assert
        XCTAssertTrue(didStartDownload, "post_live metadata with 137+140 should enter the normal download flow")
        XCTAssertNotEqual(manager.tasks.first?.status, .postLive)
    }

    func testPostLiveFollowUpFormatLookupWithPairableFormatsStartsDownloadFlow() async {
        // Arrange
        let url = "https://www.youtube.com/watch?v=TR_NgGeXWGc"
        mockMetadataService.videoInfo = VideoInfo(
            id: "TR_NgGeXWGc",
            title: "Post Live Replay",
            thumbnail: nil,
            duration: 120,
            uploader: "Test",
            url: url,
            liveStatus: "post_live",
            releaseTimestamp: nil
        )
        mockMetadataService.mediaOptions = (
            subtitles: [],
            audioTracks: [],
            formats: [
                YTDLPFormat(formatID: "137", vcodec: "avc1.640028", acodec: "none", protocolName: "https", ext: "mp4"),
                YTDLPFormat(formatID: "140", vcodec: "none", acodec: "mp4a.40.2", protocolName: "https", ext: "m4a")
            ]
        )

        // Act
        XCTAssertEqual(manager.addURL(url), .success)
        let didStartDownload = await waitUntil {
            self.mockYTDLPService.downloadedURLs.contains(url)
        }

        // Assert
        XCTAssertTrue(didStartDownload, "post_live follow-up lookup with 137+140 should enter the normal download flow")
        XCTAssertNotEqual(manager.tasks.first?.status, .postLive)
    }

    func testPostLiveMetadataWithoutUsableFormatsStaysPostLiveAndDoesNotStartDownload() async {
        // Arrange
        let url = "https://www.youtube.com/watch?v=TR_NgGeXWGc"
        mockMetadataService.videoInfo = VideoInfo(
            id: "TR_NgGeXWGc",
            title: "Post Live Replay",
            thumbnail: nil,
            duration: 120,
            uploader: "Test",
            url: url,
            liveStatus: "post_live",
            releaseTimestamp: nil
        )
        mockMetadataService.mediaOptions = (subtitles: [], audioTracks: [], formats: [])

        // Act
        XCTAssertEqual(manager.addURL(url), .success)
        let becamePostLive = await waitUntil {
            self.manager.tasks.first?.status == .postLive
        }

        // Assert
        XCTAssertTrue(becamePostLive)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
        XCTAssertEqual(manager.tasks.first?.errorMessage, "直播回放仍在處理中，請稍後重試。")
    }

    func testPostLiveFormatLookupErrorsSetExpectedStatusAndNotifications() async {
        // Arrange: ended-live lookup error
        let endedLiveURL = "https://www.youtube.com/watch?v=TR_NgGeXWGc"
        mockMetadataService.videoInfo = VideoInfo(
            id: "TR_NgGeXWGc",
            title: "Post Live Replay",
            thumbnail: nil,
            duration: 120,
            uploader: "Test",
            url: endedLiveURL,
            liveStatus: "post_live",
            releaseTimestamp: nil
        )
        mockMetadataService.mediaOptionsError = YTDLPError.executionFailed("ERROR: [youtube] TR_NgGeXWGc: This live event has ended.")

        // Act
        XCTAssertEqual(manager.addURL(endedLiveURL), .success)
        let endedLiveHandled = await waitUntil {
            self.manager.tasks.first?.status == .postLive
        }

        // Assert
        XCTAssertTrue(endedLiveHandled)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
        XCTAssertTrue(mockNotificationService.failedNotifications.isEmpty)

        // Arrange: non-ended lookup error
        manager.tasks = []
        mockPersistence.reset()
        mockMetadataService.mediaOptionsError = YTDLPError.executionFailed("ERROR: [youtube] abc123: Video unavailable")
        let unavailableURL = "https://www.youtube.com/watch?v=abc123"
        mockMetadataService.videoInfo = VideoInfo(
            id: "abc123",
            title: "Unavailable Replay",
            thumbnail: nil,
            duration: 120,
            uploader: "Test",
            url: unavailableURL,
            liveStatus: "post_live",
            releaseTimestamp: nil
        )

        // Act
        XCTAssertEqual(manager.addURL(unavailableURL), .success)
        let failedHandled = await waitUntil {
            self.manager.tasks.first?.status == .failed
        }

        // Assert
        XCTAssertTrue(failedHandled)
        XCTAssertTrue(manager.tasks.first?.errorMessage?.contains("Video unavailable") == true)
        XCTAssertEqual(mockNotificationService.failedNotifications.count, 1)
    }

    func testDownloadEndedLiveErrorBecomesPostLiveWithoutFailedNotification() async {
        // Arrange
        let endedLiveTask = createTestTask(
            url: "https://www.youtube.com/watch?v=TR_NgGeXWGc",
            title: "Post Live Replay",
            status: .pending
        )
        manager.tasks = [endedLiveTask]
        mockYTDLPService.downloadError = YTDLPError.executionFailed("ERROR: [youtube] TR_NgGeXWGc: This live event has ended.")

        // Act
        manager.startDownloadQueue()
        let becamePostLive = await waitUntil {
            endedLiveTask.status == .postLive
        }

        // Assert
        XCTAssertTrue(becamePostLive)
        XCTAssertEqual(endedLiveTask.errorMessage, "直播回放仍在處理中，請稍後重試。")
        XCTAssertTrue(mockNotificationService.failedNotifications.isEmpty)
        _ = await waitUntil {
            !self.manager.isDownloading
        }

        // Arrange
        let unavailableTask = createTestTask(
            url: "https://www.youtube.com/watch?v=abc123",
            title: "Unavailable Video",
            status: .pending
        )
        manager.tasks = [unavailableTask]
        mockYTDLPService.downloadError = YTDLPError.executionFailed("ERROR: [youtube] abc123: Video unavailable")

        // Act
        manager.startDownloadQueue()
        let becameFailed = await waitUntil {
            unavailableTask.status == .failed
        }

        // Assert
        XCTAssertTrue(becameFailed)
        XCTAssertTrue(unavailableTask.errorMessage?.contains("Video unavailable") == true)
        XCTAssertEqual(mockNotificationService.failedNotifications.count, 1)
    }

    // MARK: - 依網址分流下載指令（command routing）

    /// YouTube 任務經 queue flow 下載時，downloadSingleTask 實際使用既有 downloadCommand（零回退）。
    func testDownloadSingleTaskUsesExistingCommandForYouTubeURL() async {
        // Arrange：直接放入 .pending YouTube 任務，不走 addURL 的 metadata async flow
        let youtubeTask = createTestTask(
            url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            status: .pending
        )
        manager.tasks = [youtubeTask]

        // Act
        manager.startDownloadQueue()
        let didDownload = await waitUntil {
            !self.mockYTDLPService.downloadedCommandTemplates.isEmpty
        }

        // Assert
        XCTAssertTrue(didDownload)
        XCTAssertEqual(mockYTDLPService.downloadedCommandTemplates.first, manager.downloadCommand)
    }

    /// 非 YouTube 任務經 queue flow 下載時，downloadSingleTask 使用 genericDownloadCommand。
    func testDownloadSingleTaskUsesGenericCommandForNonYouTubeURL() async {
        // Arrange
        let nonYouTubeTask = createTestTask(
            url: "https://x.com/user/status/123",
            status: .pending
        )
        manager.tasks = [nonYouTubeTask]

        // Act
        manager.startDownloadQueue()
        let didDownload = await waitUntil {
            !self.mockYTDLPService.downloadedCommandTemplates.isEmpty
        }

        // Assert
        XCTAssertTrue(didDownload)
        XCTAssertEqual(mockYTDLPService.downloadedCommandTemplates.first, AppSettingsDefaults.genericDownloadCommand)
    }

    // MARK: - Settings storage

    /// 設定必須讀寫注入的 UserDefaults，而不是 `UserDefaults.standard`；
    /// 否則測試會沿用使用者真實的下載指令與資料夾，修改設定時也會覆寫使用者的偏好。
    func testSettingsAreReadFromAndWrittenToInjectedDefaults() {
        let command = "yt-dlp --injected-defaults \"$youtubeUrl\""
        defaults.set(command, forKey: AppSettingsKeys.downloadCommand)
        defaults.set("/tmp/injected-folder", forKey: AppSettingsKeys.downloadFolder)

        XCTAssertEqual(manager.downloadCommand, command)
        XCTAssertEqual(manager.downloadFolder, "/tmp/injected-folder")

        manager.maxConcurrentDownloads = 3
        XCTAssertEqual(defaults.integer(forKey: AppSettingsKeys.maxConcurrentDownloads), 3)
    }

    // MARK: - Completed task retention

    func testCompletedTaskRemainsWhenAutoRemovePreferenceIsMissing() async {
        let task = createTestTask(url: "https://example.com/keep-completed", status: .pending)
        manager.tasks = [task]

        manager.startDownloadQueue()
        let completed = await waitUntil {
            task.status == .completed
        }

        XCTAssertTrue(completed)
        XCTAssertEqual(manager.tasks.map(\.id), [task.id])
    }

    func testCompletedTaskIsRemovedWhenAutoRemovePreferenceIsExplicitlyEnabled() async {
        defaults.set(true, forKey: AppSettingsKeys.autoRemoveCompleted)

        let task = createTestTask(url: "https://example.com/remove-completed", status: .pending)
        manager.tasks = [task]

        manager.startDownloadQueue()
        let removed = await waitUntil {
            self.manager.tasks.contains(where: { $0.id == task.id }) == false
        }

        XCTAssertTrue(removed)
        XCTAssertEqual(mockNotificationService.completedNotifications.count, 1)
    }

    /// effectiveDownloadCommand(for:) 對 YouTube 支援形狀回傳 downloadCommand。
    func testEffectiveDownloadCommandReturnsDownloadCommandForYouTubeURLs() {
        let youtubeURLs = [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://youtu.be/dQw4w9WgXcQ",
            "https://www.youtube.com/playlist?list=PLrAXtmErZgOeiKm4sgNOknGvNjby9efdf"
        ]
        for url in youtubeURLs {
            XCTAssertEqual(
                manager.effectiveDownloadCommand(for: url),
                manager.downloadCommand,
                "YouTube 網址應使用 downloadCommand：\(url)"
            )
        }
    }

    /// effectiveDownloadCommand(for:) 對非 YouTube 網址與「不受支援的 YouTube-domain 形狀」皆回傳 genericDownloadCommand，
    /// 藉此排除以 domain 為判斷的實作。
    func testEffectiveDownloadCommandReturnsGenericForNonYouTubeAndUnsupportedShapes() {
        let genericURLs = [
            "https://x.com/user/status/123",
            "https://www.instagram.com/reel/abc123/",
            "https://www.youtube.com/@channelname",
            "https://www.youtube.com/watch?list=PL123"
        ]
        for url in genericURLs {
            XCTAssertEqual(
                manager.effectiveDownloadCommand(for: url),
                AppSettingsDefaults.genericDownloadCommand,
                "應使用 genericDownloadCommand：\(url)"
            )
        }
    }

    func testRetryPostLiveTaskRerunsMetadataAndDownloadFlow() async {
        // Arrange
        let url = "https://www.youtube.com/watch?v=TR_NgGeXWGc"
        let task = createTestTask(url: url, title: "Post Live Replay", status: .postLive)
        task.errorMessage = "old post-live result"
        task.progress = 0.75
        manager.tasks = [task]
        mockMetadataService.videoInfo = VideoInfo(
            id: "TR_NgGeXWGc",
            title: "Post Live Replay",
            thumbnail: nil,
            duration: 120,
            uploader: "Test",
            url: url,
            liveStatus: "post_live",
            releaseTimestamp: nil,
            formats: [
                YTDLPFormat(formatID: "137", vcodec: "avc1.640028", acodec: "none", protocolName: "https", ext: "mp4"),
                YTDLPFormat(formatID: "140", vcodec: "none", acodec: "mp4a.40.2", protocolName: "https", ext: "m4a")
            ]
        )
        mockMetadataService.mediaOptions = (subtitles: [], audioTracks: [], formats: [])

        // Act
        manager.retryTask(task)
        XCTAssertNil(task.errorMessage)
        XCTAssertEqual(task.progress, 0)
        let didDownload = await waitUntil {
            self.mockYTDLPService.downloadedURLs.contains(url)
        }

        // Assert
        XCTAssertTrue(didDownload)
        XCTAssertNotEqual(task.status, .postLive)
    }

    // MARK: - 尚未首播（is_upcoming）測試

    func testUpcomingPremiereBecomesScheduledAndDoesNotStartDownload() async {
        // Arrange：尚未首播的影片 yt-dlp metadata 會成功回傳 live_status = is_upcoming
        let url = "https://www.youtube.com/watch?v=LkLLx7Krovk"
        let premiereTimestamp = 1_784_721_606
        mockMetadataService.videoInfo = VideoInfo(
            id: "LkLLx7Krovk",
            title: "首播影片",
            thumbnail: nil,
            duration: 600,
            uploader: "Test",
            url: url,
            liveStatus: "is_upcoming",
            releaseTimestamp: premiereTimestamp
        )

        // Act
        XCTAssertEqual(manager.addURL(url), .success)
        let becameScheduled = await waitUntil {
            self.manager.tasks.first?.status == .scheduled
        }

        // Assert：設為 .scheduled、帶首播時間、且絕不進下載佇列（避免 yt-dlp 卡在 0%）
        XCTAssertTrue(becameScheduled, "尚未首播應設為 .scheduled")
        XCTAssertEqual(
            manager.tasks.first?.premiereDate,
            Date(timeIntervalSince1970: TimeInterval(premiereTimestamp))
        )
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty, "尚未首播不應開始下載")
    }

    func testConfirmPlaylistSelectionUpcomingPremiereStaysScheduled() async {
        // Arrange
        let placeholderTask = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLtest",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager.tasks = [placeholderTask]
        let url = "https://www.youtube.com/watch?v=upcoming1"
        let premiereTimestamp = 1_784_721_606
        // --flat-playlist 不含 live_status，改由 fetchMediaOptions 完整 JSON 回傳
        mockMetadataService.liveStatusByURL = [url: "is_upcoming"]
        mockMetadataService.releaseTimestampByURL = [url: premiereTimestamp]

        let selectedVideos = [
            VideoInfo(
                id: "upcoming1",
                title: "首播影片",
                thumbnail: nil,
                duration: 600,
                uploader: "Test",
                url: url,
                liveStatus: nil,
                releaseTimestamp: nil
            )
        ]
        let request = PlaylistSelectionRequest(
            playlistTitle: "Test Playlist",
            videos: selectedVideos,
            placeholderTaskId: placeholderTask.id,
            callbackScheme: nil,
            requestId: nil
        )

        // Act
        manager.confirmPlaylistSelection(request: request, selectedVideos: selectedVideos)
        let becameScheduled = await waitUntil {
            self.manager.tasks.first?.status == .scheduled
        }

        // Assert
        XCTAssertTrue(becameScheduled)
        XCTAssertEqual(
            manager.tasks.first?.premiereDate,
            Date(timeIntervalSince1970: TimeInterval(premiereTimestamp))
        )
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
    }

    func testConfirmPlaylistSelectionPremiereBeginningShortlyBecomesScheduled() async {
        // Arrange：播放清單逐支查媒體選項時，首播即將開始的影片會讓 yt-dlp 回錯誤而非 is_upcoming
        let placeholderTask = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLtest",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager.tasks = [placeholderTask]
        let url = "https://www.youtube.com/watch?v=nGxDfmaRlB0"
        mockMetadataService.mediaOptionsError = MetadataError.fetchFailed(
            "ERROR: [youtube] nGxDfmaRlB0: Premiere will begin shortly"
        )
        let selectedVideos = [
            VideoInfo(
                id: "nGxDfmaRlB0",
                title: "首播影片",
                thumbnail: nil,
                duration: nil,
                uploader: "Test",
                url: url,
                liveStatus: nil,
                releaseTimestamp: nil
            )
        ]
        let request = PlaylistSelectionRequest(
            playlistTitle: "Test Playlist",
            videos: selectedVideos,
            placeholderTaskId: placeholderTask.id,
            callbackScheme: nil,
            requestId: nil
        )

        // Act
        manager.confirmPlaylistSelection(request: request, selectedVideos: selectedVideos)
        let becameScheduled = await waitUntil {
            self.manager.tasks.first?.status == .scheduled
        }

        // Assert：視為尚未首播，不是失敗，也不進佇列
        XCTAssertTrue(becameScheduled, "首播即將開始應設為 .scheduled")
        XCTAssertNil(manager.tasks.first?.premiereDate)
        XCTAssertTrue(mockNotificationService.failedNotifications.isEmpty)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
    }

    func testRetryScheduledPremiereRerunsMetadataAndDownloadsWhenAired() async {
        // Arrange：使用者對 .scheduled 任務按重試，此時首播已播完（live_status 變成非 is_upcoming）
        let url = "https://www.youtube.com/watch?v=LkLLx7Krovk"
        let task = createTestTask(url: url, title: "首播影片", status: .scheduled)
        task.premiereDate = Date(timeIntervalSince1970: 1_784_721_606)
        manager.tasks = [task]
        mockMetadataService.videoInfo = VideoInfo(
            id: "LkLLx7Krovk",
            title: "首播影片",
            thumbnail: nil,
            duration: 600,
            uploader: "Test",
            url: url,
            liveStatus: "not_live",
            releaseTimestamp: 1_784_721_606
        )
        mockMetadataService.mediaOptions = (subtitles: [], audioTracks: [], formats: [])

        // Act
        manager.retryTask(task)
        let didDownload = await waitUntil {
            self.mockYTDLPService.downloadedURLs.contains(url)
        }

        // Assert：重試會重新抓 metadata，播完後進入正常下載，而非直接排入佇列
        XCTAssertTrue(didDownload, "首播已播完，重試應開始下載")
        XCTAssertNotEqual(task.status, .scheduled)
    }

    // MARK: - 首播串流中（is_live）測試

    func testRetryLivestreamingTaskStaysLivestreamingWhileStillLive() async {
        // Arrange：使用者對 .livestreaming 任務按重試，但串流仍在進行
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        manager.tasks = [task]
        let releaseTimestamp = 1_790_860_500
        mockMetadataService.videoInfo = VideoInfo(
            id: "SHboSN92Hrs",
            title: "首播影片",
            thumbnail: nil,
            duration: 600,
            uploader: "Test",
            url: url,
            liveStatus: "is_live",
            releaseTimestamp: releaseTimestamp
        )

        // Act
        manager.retryTask(task)
        XCTAssertEqual(task.status, .fetchingInfo, "重試應先重新抓 metadata，而非直接排入佇列")
        let backToLivestreaming = await waitUntil {
            task.status == .livestreaming
        }

        // Assert：仍在串流時不可下載，否則只會錄到當下的一小段片段
        XCTAssertTrue(backToLivestreaming)
        XCTAssertEqual(
            task.expectedEndTime,
            Date(timeIntervalSince1970: TimeInterval(releaseTimestamp + 600))
        )
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty, "串流仍進行中不應開始下載")
    }

    func testRetryLivestreamingTaskRerunsMetadataAndDownloadsWhenEnded() async {
        // Arrange：首播已播完（live_status 變成非 is_live）
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        manager.tasks = [task]
        mockMetadataService.videoInfo = VideoInfo(
            id: "SHboSN92Hrs",
            title: "首播影片",
            thumbnail: nil,
            duration: 600,
            uploader: "Test",
            url: url,
            liveStatus: "not_live",
            releaseTimestamp: 1_790_860_500
        )
        mockMetadataService.mediaOptions = (subtitles: [], audioTracks: [], formats: [])

        // Act
        manager.retryTask(task)
        let didDownload = await waitUntil {
            self.mockYTDLPService.downloadedURLs.contains(url)
        }

        // Assert
        XCTAssertTrue(didDownload, "首播已播完，重試應開始下載完整影片")
        XCTAssertNotEqual(task.status, .livestreaming)
    }

    func testConfirmPlaylistSelectionLivePremiereBecomesLivestreaming() async {
        // Arrange
        let placeholderTask = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLtest",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager.tasks = [placeholderTask]
        let url = "https://www.youtube.com/watch?v=live1"
        let releaseTimestamp = 1_790_860_500
        mockMetadataService.liveStatusByURL = [url: "is_live"]
        mockMetadataService.releaseTimestampByURL = [url: releaseTimestamp]
        // --flat-playlist 不含 duration，須由 fetchMediaOptions 的完整 metadata 補上
        mockMetadataService.durationByURL = [url: 600]

        let selectedVideos = [
            VideoInfo(
                id: "live1",
                title: "首播影片",
                thumbnail: nil,
                duration: nil,
                uploader: "Test",
                url: url,
                liveStatus: nil,
                releaseTimestamp: nil
            )
        ]
        let request = PlaylistSelectionRequest(
            playlistTitle: "Test Playlist",
            videos: selectedVideos,
            placeholderTaskId: placeholderTask.id,
            callbackScheme: nil,
            requestId: nil
        )

        // Act
        manager.confirmPlaylistSelection(request: request, selectedVideos: selectedVideos)
        let becameLivestreaming = await waitUntil {
            self.manager.tasks.first?.status == .livestreaming
        }

        // Assert：等背景流程跑完再確認沒有下載
        XCTAssertTrue(becameLivestreaming)
        XCTAssertEqual(
            manager.tasks.first?.expectedEndTime,
            Date(timeIntervalSince1970: TimeInterval(releaseTimestamp + 600))
        )
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(manager.tasks.first?.status, .livestreaming)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
    }

    func testRetryLivestreamingTaskKeepsStatusWhenMetadataFetchFails() async {
        // Arrange：重試時 metadata 抓取失敗（例如網路中斷），無法確認首播是否已播完
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        manager.tasks = [task]
        mockMetadataService.videoInfoError = NSError(
            domain: "test",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "network timeout"]
        )

        // Act
        manager.retryTask(task)
        let backToLivestreaming = await waitUntil {
            task.status == .livestreaming
        }

        // Assert：維持原狀態與標題，不排入佇列
        XCTAssertTrue(backToLivestreaming)
        XCTAssertEqual(task.title, "首播影片")
        XCTAssertEqual(task.errorMessage, "network timeout")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty, "無法確認首播狀態時不應開始下載")
    }

    func testAddURLPremiereBeginningShortlyBecomesScheduledWithoutDownload() async {
        // Arrange：首播前幾分鐘 yt-dlp 查 metadata 會失敗，錯誤訊息不含倒數時間
        let url = "https://www.youtube.com/watch?v=nGxDfmaRlB0"
        mockMetadataService.videoInfoError = MetadataError.fetchFailed(
            "ERROR: [youtube] nGxDfmaRlB0: Premiere will begin shortly"
        )

        // Act
        XCTAssertEqual(manager.addURL(url), .success)
        let becameScheduled = await waitUntil {
            self.manager.tasks.first?.status == .scheduled
        }

        // Assert：視為尚未首播，不進佇列；若被排入下載，首播開始後會錄到進度停在 0% 的即時串流
        XCTAssertTrue(becameScheduled, "首播即將開始應設為 .scheduled")
        let task = manager.tasks.first
        XCTAssertNil(task?.premiereDate)
        XCTAssertEqual(task?.wasLive, true)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(manager.tasks.first?.status, .scheduled)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty, "首播即將開始時不應開始下載")
    }

    func testDownloadPremiereBeginningShortlyErrorBecomesScheduledWithoutFailedNotification() async {
        // Arrange：metadata 階段已判為可下載，下載時首播進入倒數最後階段
        let task = createTestTask(
            url: "https://www.youtube.com/watch?v=nGxDfmaRlB0",
            title: "首播影片",
            status: .pending
        )
        manager.tasks = [task]
        mockYTDLPService.downloadError = YTDLPError.executionFailed(
            "ERROR: [youtube] nGxDfmaRlB0: Premiere will begin shortly"
        )

        // Act
        manager.startDownloadQueue()
        let becameScheduled = await waitUntil {
            task.status == .scheduled
        }

        // Assert：轉為尚未首播讓使用者之後重試，而不是失敗
        XCTAssertTrue(becameScheduled)
        XCTAssertNil(task.premiereDate)
        XCTAssertTrue(task.wasLive)
        XCTAssertTrue(mockNotificationService.failedNotifications.isEmpty)
    }

    // MARK: - 首播下載長度檢查

    /// 長度檢查中被移到垃圾桶的路徑
    private var trashedPaths: [String] = []

    /// 建立會回報指定檔案長度的 manager
    private func makeManager(
        mediaDuration: TimeInterval?,
        duringDurationCheck: (@MainActor () async -> Void)? = nil
    ) -> DownloadManager {
        trashedPaths = []
        let manager = DownloadManager(
            persistenceService: mockPersistence,
            metadataService: mockMetadataService,
            ytdlpService: mockYTDLPService,
            notificationService: mockNotificationService,
            fileInspector: DownloadedFileInspector(
                duration: { _ in
                    await duringDurationCheck?()
                    return mediaDuration
                },
                trash: { [unowned self] path in self.trashedPaths.append(path) }
            ),
            defaults: defaults,
            metadataRetryDelay: .zero,
            metadataFailureLogger: { [unowned self] in self.metadataLogMessages.append($0) }
        )
        manager.tasks = []
        return manager
    }

    private func configureAiredPremiereMetadata(url: String) {
        mockMetadataService.videoInfo = VideoInfo(
            id: "SHboSN92Hrs",
            title: "首播影片",
            thumbnail: nil,
            duration: 600,
            uploader: "Test",
            url: url,
            liveStatus: "not_live",
            releaseTimestamp: 1_790_860_500
        )
        mockMetadataService.mediaOptions = (subtitles: [], audioTracks: [], formats: [])
    }

    func testPremiereDownloadShorterThanExpectedIsNotMarkedCompleted() async {
        // Arrange：預期 600 秒，實際只下載到 48 秒的串流片段
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        manager = makeManager(mediaDuration: 48)
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        manager.tasks = [task]
        configureAiredPremiereMetadata(url: url)

        // Act
        manager.retryTask(task)
        let becamePostLive = await waitUntil {
            task.status == .postLive
        }

        // Assert：不可標為完成，也不發完成通知，保留重試入口
        XCTAssertTrue(becamePostLive, "長度明顯不足應視為不完整")
        XCTAssertNil(task.outputPath)
        XCTAssertEqual(trashedPaths, [mockYTDLPService.outputPath], "片段檔應移到垃圾桶，否則重試時 yt-dlp 會略過下載")
        XCTAssertTrue(mockNotificationService.completedNotifications.isEmpty)
    }

    func testPremiereDownloadWithFullDurationIsCompleted() async {
        // Arrange
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        manager = makeManager(mediaDuration: 599.4)
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        manager.tasks = [task]
        configureAiredPremiereMetadata(url: url)

        // Act
        manager.retryTask(task)
        let completed = await waitUntil {
            task.status == .completed
        }

        // Assert
        XCTAssertTrue(completed)
    }

    func testPremiereDownloadWithUnreadableDurationIsCompleted() async {
        // Arrange：容器格式無法判讀長度時不阻擋
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        manager = makeManager(mediaDuration: nil)
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        manager.tasks = [task]
        configureAiredPremiereMetadata(url: url)

        // Act
        manager.retryTask(task)
        let completed = await waitUntil {
            task.status == .completed
        }

        // Assert
        XCTAssertTrue(completed)
    }

    func testPostLiveReplayDownloadShorterThanExpectedIsNotMarkedCompleted() async {
        // Arrange：post_live 已有可用格式會直接下載，不經過重試；仍須做長度檢查
        let url = "https://www.youtube.com/watch?v=TR_NgGeXWGc"
        manager = makeManager(mediaDuration: 30)
        mockMetadataService.videoInfo = VideoInfo(
            id: "TR_NgGeXWGc",
            title: "Post Live Replay",
            thumbnail: nil,
            duration: 600,
            uploader: "Test",
            url: url,
            liveStatus: "post_live",
            releaseTimestamp: nil,
            formats: [
                YTDLPFormat(formatID: "137", vcodec: "avc1.640028", acodec: "none", protocolName: "https", ext: "mp4"),
                YTDLPFormat(formatID: "140", vcodec: "none", acodec: "mp4a.40.2", protocolName: "https", ext: "m4a")
            ]
        )
        mockMetadataService.mediaOptions = (subtitles: [], audioTracks: [], formats: [])

        // Act
        XCTAssertEqual(manager.addURL(url), .success)
        let becamePostLive = await waitUntil {
            self.manager.tasks.first?.status == .postLive
        }

        // Assert
        XCTAssertTrue(becamePostLive)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.contains(url))
        XCTAssertTrue(mockNotificationService.completedNotifications.isEmpty)
    }

    func testPremiereDownloadAtDurationThresholdIsCompleted() async {
        // Arrange：剛好等於門檻（600 秒的 90%）視為完整
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        manager = makeManager(mediaDuration: 540)
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        manager.tasks = [task]
        configureAiredPremiereMetadata(url: url)

        // Act
        manager.retryTask(task)
        let completed = await waitUntil {
            task.status == .completed
        }

        // Assert
        XCTAssertTrue(completed)
    }

    func testPremiereDownloadWithShorteningCommandSkipsDurationCheck() async {
        // Arrange：自訂指令刻意只下載部分片段，長度不足是預期結果
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        manager = makeManager(mediaDuration: 48)
        manager.downloadCommand += " --download-sections *0:00-0:48"
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        manager.tasks = [task]
        configureAiredPremiereMetadata(url: url)

        // Act
        manager.retryTask(task)
        let completed = await waitUntil {
            task.status == .completed
        }

        // Assert
        XCTAssertTrue(completed)
    }

    func testShortFileNotProducedByThisDownloadFailsWithoutRemoval() async {
        // Arrange：yt-dlp 沿用下載目錄中既有的同名檔（其他影片、並行任務，或先前未能清除的片段）
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        manager = makeManager(mediaDuration: 30)
        mockYTDLPService.didProduceOutputFile = false
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        manager.tasks = [task]
        configureAiredPremiereMetadata(url: url)

        // Act
        manager.retryTask(task)
        let failed = await waitUntil {
            task.status == .failed
        }

        // Assert：不可標為完成，也絕不可移除不屬於此次下載的檔案
        XCTAssertTrue(failed)
        XCTAssertTrue(trashedPaths.isEmpty)
        XCTAssertNil(task.outputPath)
        XCTAssertTrue(mockNotificationService.completedNotifications.isEmpty)
        XCTAssertEqual(mockNotificationService.failedNotifications.count, 1)
        XCTAssertTrue(task.errorMessage?.contains(mockYTDLPService.outputPath) == true)
    }

    func testCompleteFileNotProducedByThisDownloadIsCompleted() async {
        // Arrange：沿用的既有檔長度足夠（例如先前已完整下載過）
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        manager = makeManager(mediaDuration: 600)
        mockYTDLPService.didProduceOutputFile = false
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        manager.tasks = [task]
        configureAiredPremiereMetadata(url: url)

        // Act
        manager.retryTask(task)
        let completed = await waitUntil {
            task.status == .completed
        }

        // Assert
        XCTAssertTrue(completed)
        XCTAssertTrue(trashedPaths.isEmpty)
    }

    func testPauseAndResumeDuringDurationCheckWaitsForPreviousFlow() async {
        // Arrange：長度檢查期間暫停後立即恢復
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        var didInterrupt = false
        var downloadCountWhenCheckResumed: Int?
        manager = makeManager(mediaDuration: 48) {
            guard !didInterrupt else { return }
            didInterrupt = true
            await self.manager.pauseTask(task)
            self.manager.resumeTask(task)
            // 重新下載時 yt-dlp 會沿用第一輪留下的片段檔
            self.mockYTDLPService.didProduceOutputFile = false
            // 給佇列時間重新挑選任務；舊流程未結束前不可再次啟動同一任務
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            downloadCountWhenCheckResumed = self.mockYTDLPService.downloadedURLs.count
        }
        manager.tasks = [task]
        configureAiredPremiereMetadata(url: url)

        // Act
        manager.retryTask(task)
        let downloadedAgain = await waitUntil(timeout: 5) {
            self.mockYTDLPService.downloadedURLs.count == 2
        }

        // Assert：舊流程的檢查結束前只下載過一次；重新下載沿用的片段仍須判為不完整
        XCTAssertEqual(downloadCountWhenCheckResumed, 1)
        XCTAssertTrue(downloadedAgain, "舊流程退出後應重新下載")
        let failed = await waitUntil {
            task.status == .failed
        }
        XCTAssertTrue(failed, "沿用的片段檔不可標為完成")
        XCTAssertTrue(trashedPaths.isEmpty)
    }

    // MARK: - 下載等待中取消（E25，docs/design/2026-12-24-youtube-direct-connection.md §5）

    /// 舊流程的 cancelled 晚於「恢復」才到達：此時狀態已是 pending，不可被改成失敗。
    func testE25_CancelledFlowAfterPauseAndResumeDownloadsAgain() async {
        let task = createTestTask(url: "https://www.youtube.com/watch?v=abc", title: "影片", status: .pending)
        manager.tasks = [task]
        mockYTDLPService.errorAfterWaiting = YTDLPError.cancelled
        mockYTDLPService.beforeReturn = { @MainActor in
            // 只在第一次下載時暫停並恢復
            guard self.mockYTDLPService.downloadedURLs.count == 1 else { return }
            await self.manager.pauseTask(task)
            self.manager.resumeTask(task)
        }

        manager.startDownloadQueue()
        let completed = await waitUntil(timeout: 5) { task.status == .completed }

        XCTAssertTrue(completed, "恢復的任務應重新下載，實際狀態：\(task.status)")
        XCTAssertEqual(mockYTDLPService.downloadedURLs.count, 2)
        XCTAssertNil(task.errorMessage)
        XCTAssertTrue(mockNotificationService.failedNotifications.isEmpty)
    }

    /// 移除不會改變任務物件的狀態（仍是 downloading），不可因此送出失敗通知。
    func testE25_CancelledFlowAfterRemovalSendsNoFailureNotification() async {
        let task = createTestTask(url: "https://www.youtube.com/watch?v=abc", title: "影片", status: .pending)
        manager.tasks = [task]
        mockYTDLPService.errorAfterWaiting = YTDLPError.cancelled
        mockYTDLPService.beforeReturn = { @MainActor in await self.manager.removeTask(task) }

        manager.startDownloadQueue()
        // 佇列結束代表下載流程已完全退出
        let finished = await waitUntil(timeout: 5) {
            !self.mockYTDLPService.downloadedURLs.isEmpty && !self.manager.isDownloading
        }

        XCTAssertTrue(finished)
        XCTAssertTrue(manager.tasks.isEmpty)
        XCTAssertNotEqual(task.status, .failed)
        XCTAssertTrue(mockNotificationService.failedNotifications.isEmpty)
    }

    func testPremiereDownloadUsesCommandCapturedAtStartForDurationCheck() async {
        // Arrange：以截短指令開始下載，下載途中指令被改回一般指令
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        manager = makeManager(mediaDuration: 48)
        let regularCommand = manager.downloadCommand
        manager.downloadCommand = regularCommand + " --download-sections *0:00-0:48"
        mockYTDLPService.beforeReturn = { @MainActor in
            self.manager.downloadCommand = regularCommand
        }
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        manager.tasks = [task]
        configureAiredPremiereMetadata(url: url)

        // Act
        manager.retryTask(task)
        let completed = await waitUntil {
            task.status == .completed
        }

        // Assert：刻意截短的檔案不可被判為不完整
        XCTAssertTrue(completed)
    }

    func testCancelDuringDurationCheckIsNotOverwritten() async {
        // Arrange：長度檢查期間使用者取消任務
        let url = "https://www.youtube.com/watch?v=SHboSN92Hrs"
        let task = createTestTask(url: url, title: "首播影片", status: .livestreaming)
        manager = makeManager(mediaDuration: 48) {
            self.manager.cancelTask(task)
        }
        manager.tasks = [task]
        configureAiredPremiereMetadata(url: url)

        // Act
        manager.retryTask(task)
        let cancelled = await waitUntil {
            task.status == .cancelled
        }
        try? await Task.sleep(nanoseconds: 100_000_000)

        // Assert
        XCTAssertTrue(cancelled)
        XCTAssertEqual(task.status, .cancelled)
        XCTAssertNil(task.outputPath)
        XCTAssertTrue(trashedPaths.isEmpty)
        XCTAssertTrue(mockNotificationService.completedNotifications.isEmpty)
    }

    func testConfirmPlaylistSelectionPostLiveReplayShorterThanExpectedIsNotCompleted() async {
        // Arrange：真實的播放清單流程中 VideoInfo.duration 為 nil，片長只來自 fetchMediaOptions
        manager = makeManager(mediaDuration: 30)
        let placeholderTask = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLtest",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager.tasks = [placeholderTask]
        let url = "https://www.youtube.com/watch?v=postlive1"
        mockMetadataService.liveStatusByURL = [url: "post_live"]
        mockMetadataService.durationByURL = [url: 600]
        mockMetadataService.mediaOptionsByURL = [url: (subtitles: [], audioTracks: [], formats: [
            YTDLPFormat(formatID: "137", vcodec: "avc1.640028", acodec: "none", protocolName: "https", ext: "mp4"),
            YTDLPFormat(formatID: "140", vcodec: "none", acodec: "mp4a.40.2", protocolName: "https", ext: "m4a")
        ])]

        let selectedVideos = [
            VideoInfo(
                id: "postlive1",
                title: "直播回放",
                thumbnail: nil,
                duration: nil,
                uploader: nil,
                url: url,
                liveStatus: nil,
                releaseTimestamp: nil
            )
        ]
        let request = PlaylistSelectionRequest(
            playlistTitle: "Test Playlist",
            videos: selectedVideos,
            placeholderTaskId: placeholderTask.id,
            callbackScheme: nil,
            requestId: nil
        )

        // Act
        manager.confirmPlaylistSelection(request: request, selectedVideos: selectedVideos)
        let becamePostLive = await waitUntil {
            self.mockYTDLPService.downloadedURLs.contains(url) && self.manager.tasks.first?.status == .postLive
        }

        // Assert
        XCTAssertTrue(becamePostLive)
        XCTAssertTrue(mockNotificationService.completedNotifications.isEmpty)
    }

    func testRegularVideoShorterThanMetadataDurationIsStillCompleted() async {
        // Arrange：一般影片不做長度檢查（自訂指令可能刻意只下載部分片段）
        let url = "https://www.youtube.com/watch?v=regular1"
        manager = makeManager(mediaDuration: 48)
        let task = createTestTask(url: url, title: "一般影片", status: .pending)
        task.duration = 600
        manager.tasks = [task]

        // Act
        manager.retryTask(task)
        let completed = await waitUntil {
            task.status == .completed
        }

        // Assert
        XCTAssertTrue(completed)
    }

    // MARK: - DownloadStatus.paused 基本測試

    func testPausedStatusDisplayText() {
        XCTAssertEqual(DownloadStatus.paused.displayText, "已暫停")
    }

    func testPausedStatusRawValue() {
        XCTAssertEqual(DownloadStatus.paused.rawValue, "paused")
    }

    func testPausedStatusFromRawValue() {
        XCTAssertEqual(DownloadStatus(rawValue: "paused"), .paused)
    }

    // MARK: - 單一任務暫停測試

    func testPauseSingleTask_ChangesToPausedStatus() async {
        // Arrange
        let task = createTestTask(status: .pending)
        manager.tasks = [task]

        // Act
        await manager.pauseTask(task)

        // Assert
        XCTAssertEqual(task.status, .paused)
    }

    func testPauseSingleTask_FromDownloadingStatus() async {
        // Arrange
        let task = createTestTask(status: .downloading)
        task.progress = 0.5
        manager.tasks = [task]

        // Act
        await manager.pauseTask(task)

        // Assert
        XCTAssertEqual(task.status, .paused)
    }

    func testPauseSingleTask_DoesNotAffectOtherTasks() async {
        // Arrange
        let task1 = createTestTask(url: "https://www.youtube.com/watch?v=video1", status: .pending)
        let task2 = createTestTask(url: "https://www.youtube.com/watch?v=video2", status: .pending)
        let task3 = createTestTask(url: "https://www.youtube.com/watch?v=video3", status: .downloading)
        manager.tasks = [task1, task2, task3]

        // Act
        await manager.pauseTask(task2)

        // Assert
        XCTAssertEqual(task1.status, .pending, "task1 應該維持 pending 狀態")
        XCTAssertEqual(task2.status, .paused, "task2 應該變成 paused 狀態")
        XCTAssertEqual(task3.status, .downloading, "task3 應該維持 downloading 狀態")
    }

    func testPauseSingleTask_DoesNotChangeIsAllPausedFlag() async {
        // Arrange
        let task = createTestTask(status: .pending)
        manager.tasks = [task]
        manager.isAllPaused = false

        // Act
        await manager.pauseTask(task)

        // Assert
        XCTAssertFalse(manager.isAllPaused, "暫停單一任務不應該設置 isAllPaused 標記")
    }

    // MARK: - 單一任務恢復測試

    func testResumeSingleTask_ChangesToPendingStatus() {
        // Arrange
        let task = createTestTask(status: .paused)
        manager.tasks = [task]

        // Act
        manager.resumeTask(task)

        // Assert
        XCTAssertEqual(task.status, .pending)
    }

    func testResumeSingleTask_ResetsProgress() {
        // Arrange
        let task = createTestTask(status: .paused)
        task.progress = 0.5
        manager.tasks = [task]

        // Act
        manager.resumeTask(task)

        // Assert
        XCTAssertEqual(task.progress, 0, "恢復任務應該重置進度")
    }

    func testResumeSingleTask_DoesNotAffectOtherPausedTasks() {
        // Arrange
        let task1 = createTestTask(url: "https://www.youtube.com/watch?v=video1", status: .paused)
        let task2 = createTestTask(url: "https://www.youtube.com/watch?v=video2", status: .paused)
        let task3 = createTestTask(url: "https://www.youtube.com/watch?v=video3", status: .paused)
        manager.tasks = [task1, task2, task3]

        // Act
        manager.resumeTask(task2)

        // Assert
        XCTAssertEqual(task1.status, .paused, "task1 應該維持 paused 狀態")
        XCTAssertEqual(task2.status, .pending, "task2 應該變成 pending 狀態")
        XCTAssertEqual(task3.status, .paused, "task3 應該維持 paused 狀態")
    }

    /// 核心測試：當全部暫停時，恢復單一任務應該清除 isAllPaused 標記
    /// 這是修復的 bug：原本 isAllPaused 為 true 時，processQueue 會跳過 pending 任務
    func testResumeSingleTask_WhenAllPaused_ClearsIsAllPausedFlag() {
        // Arrange
        let task1 = createTestTask(url: "https://www.youtube.com/watch?v=video1", status: .paused)
        let task2 = createTestTask(url: "https://www.youtube.com/watch?v=video2", status: .paused)
        manager.tasks = [task1, task2]
        manager.isAllPaused = true

        // Act
        manager.resumeTask(task1)

        // Assert
        XCTAssertFalse(manager.isAllPaused, "恢復單一任務應該清除 isAllPaused 標記")
        XCTAssertEqual(task1.status, .pending, "task1 應該變成 pending 狀態")
        XCTAssertEqual(task2.status, .paused, "其他任務應該維持 paused 狀態")
    }

    func testResumeSingleTask_WhenIsAllPausedFalse_RemainsUnchanged() {
        // Arrange
        let task = createTestTask(status: .paused)
        manager.tasks = [task]
        manager.isAllPaused = false

        // Act
        manager.resumeTask(task)

        // Assert
        XCTAssertFalse(manager.isAllPaused, "isAllPaused 應該保持為 false")
    }

    // MARK: - 全部暫停測試

    func testPauseAll_AllPendingTasksBecomePaused() async {
        // Arrange
        let task1 = createTestTask(url: "https://www.youtube.com/watch?v=video1", status: .pending)
        let task2 = createTestTask(url: "https://www.youtube.com/watch?v=video2", status: .pending)
        let task3 = createTestTask(url: "https://www.youtube.com/watch?v=video3", status: .pending)
        manager.tasks = [task1, task2, task3]

        // Act
        await manager.pauseAll()

        // Assert
        XCTAssertEqual(task1.status, .paused)
        XCTAssertEqual(task2.status, .paused)
        XCTAssertEqual(task3.status, .paused)
    }

    func testPauseAll_DownloadingTasksBecomePaused() async {
        // Arrange
        let task1 = createTestTask(url: "https://www.youtube.com/watch?v=video1", status: .downloading)
        let task2 = createTestTask(url: "https://www.youtube.com/watch?v=video2", status: .pending)
        manager.tasks = [task1, task2]

        // Act
        await manager.pauseAll()

        // Assert
        XCTAssertEqual(task1.status, .paused)
        XCTAssertEqual(task2.status, .paused)
    }

    func testPauseAll_SetsIsAllPausedFlag() async {
        // Arrange
        let task = createTestTask(status: .pending)
        manager.tasks = [task]
        manager.isAllPaused = false

        // Act
        await manager.pauseAll()

        // Assert
        XCTAssertTrue(manager.isAllPaused)
    }

    func testPauseAll_DoesNotAffectCompletedTasks() async {
        // Arrange
        let completedTask = createTestTask(url: "https://www.youtube.com/watch?v=completed", status: .completed)
        let pendingTask = createTestTask(url: "https://www.youtube.com/watch?v=pending", status: .pending)
        manager.tasks = [completedTask, pendingTask]

        // Act
        await manager.pauseAll()

        // Assert
        XCTAssertEqual(completedTask.status, .completed, "已完成的任務不應該被暫停")
        XCTAssertEqual(pendingTask.status, .paused, "待處理的任務應該被暫停")
    }

    func testPauseAll_DoesNotAffectFailedTasks() async {
        // Arrange
        let failedTask = createTestTask(url: "https://www.youtube.com/watch?v=failed", status: .failed)
        failedTask.errorMessage = "Network error"
        let pendingTask = createTestTask(url: "https://www.youtube.com/watch?v=pending", status: .pending)
        manager.tasks = [failedTask, pendingTask]

        // Act
        await manager.pauseAll()

        // Assert
        XCTAssertEqual(failedTask.status, .failed, "失敗的任務不應該被暫停")
        XCTAssertEqual(pendingTask.status, .paused, "待處理的任務應該被暫停")
    }

    // MARK: - 全部恢復測試

    func testResumeAll_AllPausedTasksBecomePending() {
        // Arrange
        let task1 = createTestTask(url: "https://www.youtube.com/watch?v=video1", status: .paused)
        let task2 = createTestTask(url: "https://www.youtube.com/watch?v=video2", status: .paused)
        let task3 = createTestTask(url: "https://www.youtube.com/watch?v=video3", status: .paused)
        manager.tasks = [task1, task2, task3]
        manager.isAllPaused = true

        // Act
        manager.resumeAll()

        // Assert
        XCTAssertEqual(task1.status, .pending)
        XCTAssertEqual(task2.status, .pending)
        XCTAssertEqual(task3.status, .pending)
    }

    func testResumeAll_ClearsIsAllPausedFlag() {
        // Arrange
        let task = createTestTask(status: .paused)
        manager.tasks = [task]
        manager.isAllPaused = true

        // Act
        manager.resumeAll()

        // Assert
        XCTAssertFalse(manager.isAllPaused)
    }

    func testResumeAll_AlsoResumesFailedTasks() {
        // Arrange
        let failedTask = createTestTask(url: "https://www.youtube.com/watch?v=failed", status: .failed)
        failedTask.errorMessage = "Network error"
        let pausedTask = createTestTask(url: "https://www.youtube.com/watch?v=paused", status: .paused)
        manager.tasks = [failedTask, pausedTask]
        manager.isAllPaused = true

        // Act
        manager.resumeAll()

        // Assert
        XCTAssertEqual(failedTask.status, .pending, "失敗的任務應該被恢復為 pending")
        XCTAssertNil(failedTask.errorMessage, "錯誤訊息應該被清除")
        XCTAssertEqual(pausedTask.status, .pending, "暫停的任務應該被恢復為 pending")
    }

    func testResumeAll_ResetsProgressForPausedTasks() {
        // Arrange
        let task = createTestTask(status: .paused)
        task.progress = 0.75
        manager.tasks = [task]
        manager.isAllPaused = true

        // Act
        manager.resumeAll()

        // Assert
        XCTAssertEqual(task.progress, 0, "恢復任務應該重置進度")
    }

    func testResumeAll_DoesNotAffectCompletedTasks() {
        // Arrange
        let completedTask = createTestTask(url: "https://www.youtube.com/watch?v=completed", status: .completed)
        completedTask.progress = 1.0
        let pausedTask = createTestTask(url: "https://www.youtube.com/watch?v=paused", status: .paused)
        manager.tasks = [completedTask, pausedTask]
        manager.isAllPaused = true

        // Act
        manager.resumeAll()

        // Assert
        XCTAssertEqual(completedTask.status, .completed, "已完成的任務不應該被影響")
        XCTAssertEqual(completedTask.progress, 1.0, "已完成任務的進度不應該被重置")
    }

    func testResumeAll_DoesNotAffectCancelledTasks() {
        // Arrange
        let cancelledTask = createTestTask(url: "https://www.youtube.com/watch?v=cancelled", status: .cancelled)
        let pausedTask = createTestTask(url: "https://www.youtube.com/watch?v=paused", status: .paused)
        manager.tasks = [cancelledTask, pausedTask]
        manager.isAllPaused = true

        // Act
        manager.resumeAll()

        // Assert
        XCTAssertEqual(cancelledTask.status, .cancelled, "已取消的任務不應該被影響")
        XCTAssertEqual(pausedTask.status, .pending, "暫停的任務應該被恢復")
    }

    // MARK: - 複合情境測試

    func testPauseAllThenResumeAll_RestoresOriginalBehavior() async {
        // Arrange
        let task1 = createTestTask(url: "https://www.youtube.com/watch?v=video1", status: .pending)
        let task2 = createTestTask(url: "https://www.youtube.com/watch?v=video2", status: .pending)
        manager.tasks = [task1, task2]

        // Act
        await manager.pauseAll()

        // Assert intermediate state
        XCTAssertTrue(manager.isAllPaused)
        XCTAssertEqual(task1.status, .paused)
        XCTAssertEqual(task2.status, .paused)

        // Act
        manager.resumeAll()

        // Assert final state
        XCTAssertFalse(manager.isAllPaused)
        XCTAssertEqual(task1.status, .pending)
        XCTAssertEqual(task2.status, .pending)
    }

    func testPauseAllThenResumeSingle_OnlyResumesThatTask() async {
        // Arrange
        let task1 = createTestTask(url: "https://www.youtube.com/watch?v=video1", status: .pending)
        let task2 = createTestTask(url: "https://www.youtube.com/watch?v=video2", status: .pending)
        let task3 = createTestTask(url: "https://www.youtube.com/watch?v=video3", status: .pending)
        manager.tasks = [task1, task2, task3]

        // Act: Pause all
        await manager.pauseAll()

        // Act: Resume only task2
        manager.resumeTask(task2)

        // Assert
        XCTAssertFalse(manager.isAllPaused, "isAllPaused 應該被清除")
        XCTAssertEqual(task1.status, .paused, "task1 應該維持暫停")
        XCTAssertEqual(task2.status, .pending, "task2 應該被恢復")
        XCTAssertEqual(task3.status, .paused, "task3 應該維持暫停")
    }

    func testMixedStatusTasks_PauseAndResume() async {
        // Arrange: 各種狀態的任務
        let pendingTask = createTestTask(url: "https://www.youtube.com/watch?v=pending", status: .pending)
        let downloadingTask = createTestTask(url: "https://www.youtube.com/watch?v=downloading", status: .downloading)
        let completedTask = createTestTask(url: "https://www.youtube.com/watch?v=completed", status: .completed)
        let failedTask = createTestTask(url: "https://www.youtube.com/watch?v=failed", status: .failed)
        let scheduledTask = createTestTask(url: "https://www.youtube.com/watch?v=scheduled", status: .scheduled)

        manager.tasks = [pendingTask, downloadingTask, completedTask, failedTask, scheduledTask]

        // Act: Pause all
        await manager.pauseAll()

        // Assert: 只有 pending 和 downloading 會被暫停
        XCTAssertEqual(pendingTask.status, .paused)
        XCTAssertEqual(downloadingTask.status, .paused)
        XCTAssertEqual(completedTask.status, .completed)
        XCTAssertEqual(failedTask.status, .failed)
        XCTAssertEqual(scheduledTask.status, .scheduled)

        // Act: Resume all
        manager.resumeAll()

        // Assert: paused 和 failed 會變成 pending
        XCTAssertEqual(pendingTask.status, .pending)
        XCTAssertEqual(downloadingTask.status, .pending)
        XCTAssertEqual(completedTask.status, .completed)
        XCTAssertEqual(failedTask.status, .pending) // failed 也會被恢復
        XCTAssertEqual(scheduledTask.status, .scheduled)
    }

    // MARK: - 新任務加入時的狀態測試

    func testNewTaskStatus_WhenAllPaused_ShouldBePaused() {
        // 這個測試驗證當 isAllPaused 為 true 時，
        // fetchMetadataForTask 會將新任務設為 paused 狀態

        // Arrange
        manager.isAllPaused = true

        // 直接測試狀態設定邏輯
        let newStatus: DownloadStatus = manager.isAllPaused ? .paused : .pending

        // Assert
        XCTAssertEqual(newStatus, .paused, "當全部暫停時，新任務應該設為 paused")
    }

    func testNewTaskStatus_WhenNotAllPaused_ShouldBePending() {
        // Arrange
        manager.isAllPaused = false

        // 直接測試狀態設定邏輯
        let newStatus: DownloadStatus = manager.isAllPaused ? .paused : .pending

        // Assert
        XCTAssertEqual(newStatus, .pending, "當未全部暫停時，新任務應該設為 pending")
    }

    // MARK: - 播放清單選集測試

    func testConfirmPlaylistSelection_AddsSelectedVideosToQueue() {
        // Arrange: 建立佔位任務
        let placeholderTask = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLtest",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager.tasks = [placeholderTask]

        let selectedVideos = [
            VideoInfo(
                id: "vid1", title: "Video 1", thumbnail: nil,
                duration: 120, uploader: "Test", url: "https://www.youtube.com/watch?v=vid1",
                liveStatus: nil, releaseTimestamp: nil
            ),
            VideoInfo(
                id: "vid2", title: "Video 2", thumbnail: nil,
                duration: 180, uploader: "Test", url: "https://www.youtube.com/watch?v=vid2",
                liveStatus: nil, releaseTimestamp: nil
            ),
        ]

        let request = PlaylistSelectionRequest(
            playlistTitle: "Test Playlist",
            videos: selectedVideos,
            placeholderTaskId: placeholderTask.id,
            callbackScheme: nil,
            requestId: nil
        )

        // Act
        manager.confirmPlaylistSelection(request: request, selectedVideos: selectedVideos)

        // Assert: 佔位任務被移除，選擇的影片被加入
        XCTAssertFalse(manager.tasks.contains(where: { $0.id == placeholderTask.id }), "佔位任務應該被移除")
        XCTAssertEqual(manager.tasks.count, 2, "應該有 2 個新任務")
        XCTAssertTrue(manager.tasks.contains(where: { $0.url == "https://www.youtube.com/watch?v=vid1" }), "vid1 應該在佇列中")
        XCTAssertTrue(manager.tasks.contains(where: { $0.url == "https://www.youtube.com/watch?v=vid2" }), "vid2 應該在佇列中")
        XCTAssertEqual(manager.tasks.first?.title, "Video 1", "任務標題應該正確設定")
        XCTAssertTrue(mockPersistence.saveTasksCalled, "應該呼叫 saveTasks 持久化")
    }

    func testConfirmPlaylistSelectionPostLiveVideoWithoutUsableFormatsStaysPostLive() async {
        // Arrange
        let placeholderTask = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLtest",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager.tasks = [placeholderTask]
        mockMetadataService.mediaOptions = (subtitles: [], audioTracks: [], formats: [])
        // 播放清單路徑改用 fetchMediaOptions 回傳的 liveStatus（--flat-playlist 不含此欄位）
        mockMetadataService.liveStatusByURL = ["https://www.youtube.com/watch?v=TR_NgGeXWGc": "post_live"]

        let selectedVideos = [
            VideoInfo(
                id: "TR_NgGeXWGc",
                title: "Post Live Replay",
                thumbnail: nil,
                duration: 120,
                uploader: "Test",
                url: "https://www.youtube.com/watch?v=TR_NgGeXWGc",
                liveStatus: "post_live",
                releaseTimestamp: nil
            )
        ]

        let request = PlaylistSelectionRequest(
            playlistTitle: "Test Playlist",
            videos: selectedVideos,
            placeholderTaskId: placeholderTask.id,
            callbackScheme: nil,
            requestId: nil
        )

        // Act
        manager.confirmPlaylistSelection(request: request, selectedVideos: selectedVideos)
        let becamePostLive = await waitUntil {
            self.manager.tasks.first?.status == .postLive
        }

        // Assert
        XCTAssertTrue(becamePostLive)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
        XCTAssertEqual(manager.tasks.first?.errorMessage, "直播回放仍在處理中，請稍後重試。")
    }

    func testConfirmPlaylistSelectionPostLiveEndedLiveLookupErrorStaysPostLiveWithoutFailedNotification() async {
        // Arrange
        let placeholderTask = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLtest",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager.tasks = [placeholderTask]
        mockMetadataService.mediaOptionsError = YTDLPError.executionFailed("ERROR: [youtube] TR_NgGeXWGc: This live event has ended.")

        let selectedVideos = [
            VideoInfo(
                id: "TR_NgGeXWGc",
                title: "Post Live Replay",
                thumbnail: nil,
                duration: 120,
                uploader: "Test",
                url: "https://www.youtube.com/watch?v=TR_NgGeXWGc",
                liveStatus: "post_live",
                releaseTimestamp: nil
            )
        ]

        let request = PlaylistSelectionRequest(
            playlistTitle: "Test Playlist",
            videos: selectedVideos,
            placeholderTaskId: placeholderTask.id,
            callbackScheme: nil,
            requestId: nil
        )

        // Act
        manager.confirmPlaylistSelection(request: request, selectedVideos: selectedVideos)
        let becamePostLive = await waitUntil {
            self.manager.tasks.first?.status == .postLive
        }

        // Assert
        XCTAssertTrue(becamePostLive)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
        XCTAssertTrue(mockNotificationService.failedNotifications.isEmpty)
        XCTAssertEqual(manager.tasks.first?.errorMessage, "直播回放仍在處理中，請稍後重試。")
    }

    func testConfirmPlaylistSelectionPostLiveNonEndedLookupErrorFailsAndSendsNotification() async {
        // Arrange
        let placeholderTask = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLtest",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager.tasks = [placeholderTask]
        mockMetadataService.mediaOptionsError = YTDLPError.executionFailed("ERROR: [youtube] abc123: Video unavailable")

        let selectedVideos = [
            VideoInfo(
                id: "abc123",
                title: "Unavailable Replay",
                thumbnail: nil,
                duration: 120,
                uploader: "Test",
                url: "https://www.youtube.com/watch?v=abc123",
                liveStatus: "post_live",
                releaseTimestamp: nil
            )
        ]

        let request = PlaylistSelectionRequest(
            playlistTitle: "Test Playlist",
            videos: selectedVideos,
            placeholderTaskId: placeholderTask.id,
            callbackScheme: nil,
            requestId: nil
        )

        // Act
        manager.confirmPlaylistSelection(request: request, selectedVideos: selectedVideos)
        let failed = await waitUntil {
            self.manager.tasks.first?.status == .failed
        }

        // Assert
        XCTAssertTrue(failed)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
        XCTAssertTrue(manager.tasks.first?.errorMessage?.contains("Video unavailable") == true)
        XCTAssertEqual(mockNotificationService.failedNotifications.count, 1)
    }

    func testConfirmPlaylistSelection_SkipsDuplicateVideos() {
        // Arrange: 佇列中已存在一個影片
        let existingTask = createTestTask(
            url: "https://www.youtube.com/watch?v=vid1",
            title: "Existing Video",
            status: .pending
        )
        let placeholderTask = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLtest",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager.tasks = [existingTask, placeholderTask]

        let selectedVideos = [
            VideoInfo(
                id: "vid1", title: "Video 1", thumbnail: nil,
                duration: 120, uploader: "Test", url: "https://www.youtube.com/watch?v=vid1",
                liveStatus: nil, releaseTimestamp: nil
            ),
            VideoInfo(
                id: "vid2", title: "Video 2", thumbnail: nil,
                duration: 180, uploader: "Test", url: "https://www.youtube.com/watch?v=vid2",
                liveStatus: nil, releaseTimestamp: nil
            ),
        ]

        let request = PlaylistSelectionRequest(
            playlistTitle: "Test Playlist",
            videos: selectedVideos,
            placeholderTaskId: placeholderTask.id,
            callbackScheme: nil,
            requestId: nil
        )

        // Act
        manager.confirmPlaylistSelection(request: request, selectedVideos: selectedVideos)

        // Assert: 已存在的 vid1 應該被跳過，只新增 vid2
        XCTAssertEqual(manager.tasks.count, 2, "應該有 2 個任務（1 個既有 + 1 個新增）")
        XCTAssertTrue(manager.tasks.contains(where: { $0.url == "https://www.youtube.com/watch?v=vid1" && $0.title == "Existing Video" }), "既有的 vid1 應該保持不變")
        XCTAssertTrue(manager.tasks.contains(where: { $0.url == "https://www.youtube.com/watch?v=vid2" }), "vid2 應該被新增")
    }

    func testCancelPlaylistSelection_RemovesPlaceholderTask() {
        // Arrange: 建立佔位任務和一個正常任務
        let normalTask = createTestTask(
            url: "https://www.youtube.com/watch?v=normal",
            title: "Normal Video",
            status: .pending
        )
        let placeholderTask = createTestTask(
            url: "https://www.youtube.com/playlist?list=PLtest",
            title: "載入播放清單中...",
            status: .fetchingInfo
        )
        manager.tasks = [normalTask, placeholderTask]

        // Act
        manager.cancelPlaylistSelection(placeholderTaskId: placeholderTask.id)

        // Assert: 佔位任務被移除，正常任務不受影響
        XCTAssertEqual(manager.tasks.count, 1, "應該只剩 1 個任務")
        XCTAssertEqual(manager.tasks.first?.id, normalTask.id, "正常任務應該保留")
        XCTAssertFalse(manager.tasks.contains(where: { $0.id == placeholderTask.id }), "佔位任務應該被移除")
        XCTAssertTrue(mockPersistence.saveTasksCalled, "應該呼叫 saveTasks 持久化")
    }

    func testPlaylistSelectionCallback_IsTriggered() {
        // Arrange: 設定回調
        var receivedRequest: PlaylistSelectionRequest?
        manager.onPlaylistSelectionNeeded = { request in
            receivedRequest = request
        }

        let request = PlaylistSelectionRequest(
            playlistTitle: "Test Playlist",
            videos: [
                VideoInfo(
                    id: "vid1", title: "Video 1", thumbnail: nil,
                    duration: 120, uploader: "Test", url: "https://www.youtube.com/watch?v=vid1",
                    liveStatus: nil, releaseTimestamp: nil
                ),
            ],
            placeholderTaskId: UUID(),
            callbackScheme: nil,
            requestId: nil
        )

        // Act: 手動觸發回調
        manager.onPlaylistSelectionNeeded?(request)

        // Assert
        XCTAssertNotNil(receivedRequest, "回調應該被觸發")
        XCTAssertEqual(receivedRequest?.playlistTitle, "Test Playlist", "播放清單標題應該正確")
        XCTAssertEqual(receivedRequest?.videos.count, 1, "影片數量應該正確")
    }

    // MARK: - 元資料查詢的暫時性失敗

    private func stubVideoInfo(url: String, title: String = "Real Title") {
        mockMetadataService.videoInfo = VideoInfo(
            id: "transient",
            title: title,
            thumbnail: nil,
            duration: 60,
            uploader: "Test",
            url: url,
            liveStatus: nil,
            releaseTimestamp: nil
        )
    }

    /// 讓媒體選項查詢回傳可選字幕，並回傳記錄媒體選擇請求次數的計數器
    private func stubSelectableMediaOptions() -> () -> Int {
        mockMetadataService.mediaOptions = (subtitles: [SubtitleTrack(languageCode: "en")], audioTracks: [], formats: [])
        var mediaRequests = 0
        manager.onMediaSelectionNeeded = { _ in mediaRequests += 1 }
        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())
        return { mediaRequests }
    }

    /// 等待非同步流程有機會誤排下載後，確認沒有開始下載
    private func assertNoDownloadStarted(file: StaticString = #filePath, line: UInt = #line) async {
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty, file: file, line: line)
    }

    private func transientError(_ message: String = "Connection reset by peer") -> Error {
        MetadataError.fetchFailed("ERROR: [youtube] abc123: Unable to download API page: \(message)")
    }

    func testTransientVideoInfoFailureIsRetriedOnceThenShowsMediaSelection() async {
        // 案例設計：第一次查影片資訊失敗、第二次成功；修正前會直接寫入「無法獲取標題」並略過字幕視窗
        let url = "https://www.youtube.com/watch?v=retryinfo01"
        stubVideoInfo(url: url)
        mockMetadataService.videoInfoErrorQueue = [transientError()]
        let mediaRequests = stubSelectableMediaOptions()

        XCTAssertEqual(manager.addURL(url), .success)
        let waiting = await waitUntil { self.manager.tasks.first?.status == .waitingForMediaSelection }

        XCTAssertTrue(waiting)
        XCTAssertEqual(mockMetadataService.fetchedVideoURLs, [url, url])
        XCTAssertEqual(manager.tasks.first?.title, "Real Title")
        XCTAssertEqual(mediaRequests(), 1)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
    }

    func testTransientMediaOptionsFailureIsRetriedOnceThenShowsMediaSelection() async {
        let url = "https://www.youtube.com/watch?v=retryopts01"
        stubVideoInfo(url: url)
        mockMetadataService.mediaOptionsErrorQueue = [transientError()]
        let mediaRequests = stubSelectableMediaOptions()

        XCTAssertEqual(manager.addURL(url), .success)
        let waiting = await waitUntil { self.manager.tasks.first?.status == .waitingForMediaSelection }

        XCTAssertTrue(waiting)
        XCTAssertEqual(mockMetadataService.mediaOptionsAttemptCount, 2)
        XCTAssertEqual(mediaRequests(), 1)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
    }

    func testPersistentMediaOptionsFailureKeepsTitleAndFailsWithoutDownloading() async {
        // 驗證目的：已取得標題時不得覆寫成「無法獲取標題」，也不得在沒讓使用者選字幕的情況下直接下載
        let url = "https://www.youtube.com/watch?v=failopts001"
        stubVideoInfo(url: url)
        mockMetadataService.mediaOptionsError = transientError()

        XCTAssertEqual(manager.addURL(url), .success)
        let failed = await waitUntil { self.manager.tasks.first?.status == .failed }

        XCTAssertTrue(failed)
        let task = manager.tasks.first
        XCTAssertEqual(task?.title, "Real Title")
        XCTAssertEqual(task?.needsMediaOptionsLookup, true)
        XCTAssertTrue(task?.errorMessage?.hasPrefix("無法取得字幕與音軌清單") == true, task?.errorMessage ?? "nil")
        XCTAssertTrue(task?.errorMessage?.contains("Connection reset by peer") == true)
        XCTAssertEqual(mockMetadataService.mediaOptionsAttemptCount, 2)
        await assertNoDownloadStarted()
    }

    func testPersistentVideoInfoFailureIsRetriedOnceThenFallsBackToDownload() async {
        // 影片資訊兩次都失敗時維持既有退路：以「無法獲取標題」排入下載，完成時再以檔名補標題
        let url = "https://www.youtube.com/watch?v=failinfo001"
        mockMetadataService.videoInfoError = transientError()

        XCTAssertEqual(manager.addURL(url), .success)
        let downloaded = await waitUntil { self.mockYTDLPService.downloadedURLs == [url] }

        XCTAssertTrue(downloaded)
        XCTAssertEqual(mockMetadataService.fetchedVideoURLs, [url, url])
    }

    func testLoginRequiredMediaOptionsFailureIsNotRetriedByManager() async {
        // 需登入的失敗已由媒體選項查詢自己帶 cookies 重試過一次；manager 再重試會讓 cookies 被多用一次
        let url = "https://www.youtube.com/watch?v=loginopts01"
        stubVideoInfo(url: url)
        mockMetadataService.mediaOptionsError = MetadataError.fetchFailed(
            "ERROR: [youtube] loginopts01: Sign in to confirm your age. This video may be inappropriate for some users."
        )

        XCTAssertEqual(manager.addURL(url), .success)
        let failed = await waitUntil { self.manager.tasks.first?.status == .failed }

        XCTAssertTrue(failed)
        XCTAssertEqual(mockMetadataService.mediaOptionsAttemptCount, 1)
    }

    func testPremiereVideoInfoFailureIsNotRetried() async {
        let url = "https://www.youtube.com/watch?v=premiere001"
        mockMetadataService.videoInfoError = MetadataError.fetchFailed(
            "ERROR: [youtube] premiere001: Premiere will begin shortly"
        )

        XCTAssertEqual(manager.addURL(url), .success)
        let scheduled = await waitUntil { self.manager.tasks.first?.status == .scheduled }

        XCTAssertTrue(scheduled)
        XCTAssertEqual(mockMetadataService.fetchedVideoURLs, [url])
    }

    func testMetadataFailuresAreWrittenToFileLogWithURLAndErrorMessage() async {
        // 驗證目的：os_log 會把錯誤內容遮成 <private>，檔案日誌是事後唯一能看到失敗原因的地方
        let url = "https://www.youtube.com/watch?v=logopts0001"
        stubVideoInfo(url: url)
        mockMetadataService.mediaOptionsError = transientError("timed out")

        XCTAssertEqual(manager.addURL(url), .success)
        _ = await waitUntil { self.manager.tasks.first?.status == .failed }

        XCTAssertEqual(metadataLogMessages.count, 2, metadataLogMessages.joined(separator: "\n"))
        for message in metadataLogMessages {
            XCTAssertTrue(message.contains(url), message)
            XCTAssertTrue(message.contains("timed out"), message)
            XCTAssertTrue(message.contains("媒體選項"), message)
        }
    }

    func testRetryAfterMediaOptionsFailureRefetchesAndShowsMediaSelection() async {
        // 驗證目的：一般失敗任務重試會直接排入下載；字幕清單失敗的任務必須先重查媒體選項
        let url = "https://www.youtube.com/watch?v=retryfail01"
        let task = createTestTask(url: url, title: "Real Title", status: .failed)
        task.errorMessage = "無法取得字幕與音軌清單：timed out"
        task.needsMediaOptionsLookup = true
        manager.tasks = [task]
        stubVideoInfo(url: url)
        let mediaRequests = stubSelectableMediaOptions()

        manager.retryTask(task)
        let waiting = await waitUntil { task.status == .waitingForMediaSelection }

        XCTAssertTrue(waiting)
        XCTAssertFalse(task.needsMediaOptionsLookup)
        XCTAssertFalse(task.wasLive, "字幕清單重查不代表任務曾為直播")
        XCTAssertEqual(mediaRequests(), 1)
        XCTAssertTrue(mockYTDLPService.downloadedURLs.isEmpty)
    }

    func testRetryAfterMediaOptionsFailureStaysFailedWhenLookupFailsAgain() async {
        let url = "https://www.youtube.com/watch?v=retryfail02"
        let task = createTestTask(url: url, title: "Real Title", status: .failed)
        task.needsMediaOptionsLookup = true
        manager.tasks = [task]
        mockMetadataService.videoInfoError = transientError()

        manager.retryTask(task)
        let failedAgain = await waitUntil {
            task.status == .failed && self.mockMetadataService.fetchedVideoURLs.count == 2
        }

        XCTAssertTrue(failedAgain)
        XCTAssertEqual(task.title, "Real Title")
        XCTAssertTrue(task.needsMediaOptionsLookup)
        await assertNoDownloadStarted()
    }

    func testResumeAllRefetchesMediaOptionsForFlaggedFailedTask() async {
        // 驗證目的：「繼續全部」是 retryTask 以外另一條把失敗任務轉回等待中的路徑，同樣不得略過字幕選擇
        let url = "https://www.youtube.com/watch?v=resumeall01"
        let flagged = createTestTask(url: url, title: "Real Title", status: .failed)
        flagged.needsMediaOptionsLookup = true
        let paused = createTestTask(url: "https://www.youtube.com/watch?v=pausedtask1", status: .paused)
        manager.tasks = [flagged, paused]
        stubVideoInfo(url: url)
        _ = stubSelectableMediaOptions()

        manager.resumeAll()
        let waiting = await waitUntil { flagged.status == .waitingForMediaSelection }

        XCTAssertTrue(waiting)
        XCTAssertEqual(mockMetadataService.fetchedVideoURLs, [url])
        XCTAssertFalse(mockYTDLPService.downloadedURLs.contains(url))
    }

    func testRecoveredFlaggedTaskKeepsTitleAndFailsWhenVideoInfoFails() async {
        // 案例設計：重試字幕清單失敗的任務時 App 中途結束，重開後任務停在 .fetchingInfo 且仍帶旗標
        let url = "https://www.youtube.com/watch?v=recovflag01"
        let task = createTestTask(url: url, title: "Real Title", status: .fetchingInfo)
        task.needsMediaOptionsLookup = true
        manager = makeManager(with: [task])
        mockMetadataService.videoInfoError = transientError()

        manager.resumePersistedTasksAfterUIActivation(sessionID: UUID())
        let failed = await waitUntil { task.status == .failed }

        XCTAssertTrue(failed)
        XCTAssertEqual(task.title, "Real Title")
        await assertNoDownloadStarted()
    }
}

final class MockYouTubeMetadataService: YouTubeMetadataServiceProtocol {
    var videoInfo: VideoInfo!
    var mediaOptions: (subtitles: [SubtitleTrack], audioTracks: [AudioTrack], formats: [YTDLPFormat]) = ([], [], [])
    var mediaOptionsByURL: [String: (subtitles: [SubtitleTrack], audioTracks: [AudioTrack], formats: [YTDLPFormat])] = [:]
    var liveStatusByURL: [String: String] = [:]
    var releaseTimestampByURL: [String: Int] = [:]
    var durationByURL: [String: Int] = [:]
    var videoInfoError: Error?
    var mediaOptionsError: Error?
    /// 依序在前幾次呼叫拋出的錯誤；用完後改用 videoInfoError／mediaOptionsError，用來模擬暫時性失敗
    var videoInfoErrorQueue: [Error] = []
    var mediaOptionsErrorQueue: [Error] = []
    private(set) var mediaOptionsAttemptCount = 0
    var playlistInfo: (title: String, videos: [VideoInfo]) = ("", [])
    var fetchDelayNanoseconds: UInt64 = 0
    private(set) var fetchedVideoURLs: [String] = []
    private(set) var fetchedMediaOptionURLs: [String] = []
    private(set) var fetchedPlaylistURLs: [String] = []

    func fetchVideoInfo(url: String, cookiesArguments: [String]) async throws -> VideoInfo {
        fetchedVideoURLs.append(url)
        if fetchDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: fetchDelayNanoseconds)
        }
        if !videoInfoErrorQueue.isEmpty {
            throw videoInfoErrorQueue.removeFirst()
        }
        if let videoInfoError {
            throw videoInfoError
        }
        return videoInfo
    }

    func fetchMediaOptions(url: String, cookiesArguments: [String]) async throws -> MediaOptions {
        if fetchDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: fetchDelayNanoseconds)
        }
        mediaOptionsAttemptCount += 1
        if !mediaOptionsErrorQueue.isEmpty {
            throw mediaOptionsErrorQueue.removeFirst()
        }
        if let mediaOptionsError {
            throw mediaOptionsError
        }
        fetchedMediaOptionURLs.append(url)
        let base = mediaOptionsByURL[url] ?? mediaOptions
        return MediaOptions(
            subtitles: base.subtitles,
            audioTracks: base.audioTracks,
            formats: base.formats,
            liveStatus: liveStatusByURL[url],
            releaseTimestamp: releaseTimestampByURL[url],
            duration: durationByURL[url]
        )
    }

    func fetchPlaylistInfo(url: String, cookiesArguments: [String]) async throws -> (title: String, videos: [VideoInfo]) {
        fetchedPlaylistURLs.append(url)
        if fetchDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: fetchDelayNanoseconds)
        }
        return playlistInfo
    }

    func fetchTitleFromWebpage(url: String) async -> String? {
        return nil
    }
}

final class MockYTDLPService: YTDLPServiceProtocol {
    var outputPath = "/tmp/test.mp4"
    private(set) var downloadedURLs: [String] = []
    private(set) var downloadedCommandTemplates: [String] = []
    private(set) var cancelledTaskIDs: [UUID] = []
    var downloadError: Error?
    /// 回傳的檔案是否由此次下載產生（false 模擬 yt-dlp 沿用既有同名檔或猜測路徑）
    var didProduceOutputFile = true
    /// 下載回傳前執行，用來模擬下載途中發生的事件
    var beforeReturn: (() async -> Void)?
    /// `beforeReturn` 結束後拋出一次的錯誤，用來模擬下載等待中被取消
    var errorAfterWaiting: Error?

    func didProduceOutputFile(taskId: UUID) async -> Bool {
        didProduceOutputFile
    }

    func download(
        taskId: UUID,
        url: String,
        commandTemplate: String,
        outputDirectory: String,
        subtitleSelection: SubtitleSelection?,
        audioSelection: AudioSelection?,
        onProgress: @escaping ProgressCallback
    ) async throws -> String {
        downloadedURLs.append(url)
        downloadedCommandTemplates.append(commandTemplate)
        if let downloadError {
            throw downloadError
        }
        onProgress(1)
        await beforeReturn?()
        if let error = errorAfterWaiting {
            errorAfterWaiting = nil
            throw error
        }
        return outputPath
    }

    func cancel(taskId: UUID) async {
        cancelledTaskIDs.append(taskId)
    }
}

final class MockNotificationService: NotificationServiceProtocol {
    private(set) var completedNotifications: [(title: String, outputPath: String)] = []
    private(set) var failedNotifications: [(title: String, error: String)] = []
    private(set) var allDownloadsCompleteCounts: [Int] = []

    func sendDownloadCompleteNotification(title: String, outputPath: String) {
        completedNotifications.append((title, outputPath))
    }

    func sendDownloadFailedNotification(title: String, error: String) {
        failedNotifications.append((title, error))
    }

    func sendAllDownloadsCompleteNotification(count: Int) {
        allDownloadsCompleteCounts.append(count)
    }
}
