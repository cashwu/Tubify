import XCTest
@testable import Tubify

/// 「送到 Downie」的顯示條件與送出內容。編號 E1～E7、E9、E10 對應 docs/design/2027-01-01-send-to-downie.md §5。
///
/// App 路徑與開啟動作一律注入，不查詢也不啟動真的 Downie；
/// 右鍵選單、提示畫面，以及 Downie 是否真的收到連結（E8）由手動驗收確認。
@MainActor
final class DownieHandoffTests: XCTestCase {

    private static let sampleURL = "https://ethanhuang13.plus/foreground-session-21-what-it-means-to-be-good-at-ai/"
    private nonisolated static let appURL = URL(fileURLWithPath: "/Applications/Downie 4.app")

    // MARK: - 顯示條件

    func testE1_FailedTaskOutsideYouTubeCanBeSent() {
        XCTAssertTrue(makeHandoff().canSend(failedTask(Self.sampleURL)))
    }

    func testE3_YouTubeHostsCannotBeSent() {
        // 後兩個網址使用通用下載指令，但仍屬於 YouTube 網域
        let urls = [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://youtu.be/dQw4w9WgXcQ",
            "https://www.youtube.com/live/abc",
            "https://m.youtube.com/@name"
        ]
        for url in urls {
            XCTAssertFalse(makeHandoff().canSend(failedTask(url)), url)
        }
    }

    func testE4_YouTubeAddressInQueryDoesNotCountAsYouTubeHost() {
        XCTAssertTrue(makeHandoff().canSend(failedTask("https://example.com/?u=youtu.be/abc")))
    }

    func testE5_OnlyFailedStatusCanBeSent() {
        let otherStatuses: [DownloadStatus] = [
            .pending, .fetchingInfo, .waitingForMediaSelection, .downloading, .paused,
            .completed, .cancelled, .scheduled, .livestreaming, .postLive
        ]
        for status in otherStatuses {
            let task = DownloadTask(url: Self.sampleURL, status: status)
            XCTAssertFalse(makeHandoff().canSend(task), status.rawValue)
        }
    }

    func testE6_CannotSendWhenDownieIsNotInstalled() {
        XCTAssertFalse(makeHandoff(app: nil).canSend(failedTask(Self.sampleURL)))
    }

    func testE10_URLWithoutHostCannotBeSent() {
        XCTAssertFalse(makeHandoff().canSend(failedTask("https://")))
    }

    // MARK: - 送出

    func testE1_SendPassesOriginalLinkAndKeepsTaskUnchanged() async throws {
        let task = failedTask(Self.sampleURL)
        let before = try JSONEncoder().encode(task)
        let opened = OpenedLinks()

        try await makeHandoff(opened: opened).send(task)

        XCTAssertEqual(opened.links, [Self.sampleURL])
        XCTAssertEqual(opened.apps, [Self.appURL])
        XCTAssertEqual(try decodedObject(JSONEncoder().encode(task)), try decodedObject(before))
    }

    func testE2_SendKeepsValidEscapesVerbatim() async throws {
        let url = "https://cdn.example.com/a/index.m3u8?token=x%2Fy&u=x%252Fy"
        let opened = OpenedLinks()

        try await makeHandoff(opened: opened).send(failedTask(url))

        XCTAssertEqual(opened.links, [url])
    }

    func testE9_SendEncodesInvalidCharactersWithoutReencodingEscapes() async throws {
        let opened = OpenedLinks()
        let handoff = makeHandoff(opened: opened)

        try await handoff.send(failedTask("https://example.com/?q=影片&t=x%2Fy"))
        try await handoff.send(failedTask("https://example.com/[1080p]影片.mp4?t=x%2Fy"))

        XCTAssertEqual(opened.links, [
            "https://example.com/?q=%E5%BD%B1%E7%89%87&t=x%2Fy",
            "https://example.com/%5B1080p%5D%E5%BD%B1%E7%89%87.mp4?t=x%2Fy"
        ])
    }

    func testE7_SendReportsMissingAppAndKeepsTaskUnchanged() async throws {
        let task = failedTask(Self.sampleURL)
        let before = try JSONEncoder().encode(task)
        let opened = OpenedLinks()

        let message = await errorMessage(from: makeHandoff(app: nil, opened: opened), sending: task)

        XCTAssertEqual(message, "找不到 Downie 4。")
        XCTAssertEqual(opened.links, [])
        XCTAssertEqual(try decodedObject(JSONEncoder().encode(task)), try decodedObject(before))
    }

    func testE7_SendReportsSystemErrorAndKeepsTaskUnchanged() async throws {
        let task = failedTask(Self.sampleURL)
        let before = try JSONEncoder().encode(task)
        let handoff = DownieHandoff(locateApp: { Self.appURL }, open: { _, _ in
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "系統拒絕開啟"])
        })

        let message = await errorMessage(from: handoff, sending: task)

        XCTAssertEqual(message, "系統拒絕開啟")
        XCTAssertEqual(try decodedObject(JSONEncoder().encode(task)), try decodedObject(before))
    }

    // MARK: - 輔助

    private final class OpenedLinks {
        var links: [String] = []
        var apps: [URL] = []
    }

    private func makeHandoff(app: URL? = appURL, opened: OpenedLinks = OpenedLinks()) -> DownieHandoff {
        DownieHandoff(locateApp: { app }, open: { link, app in
            opened.links.append(link.absoluteString)
            opened.apps.append(app)
        })
    }

    private func failedTask(_ url: String) -> DownloadTask {
        DownloadTask(url: url, title: "範例", status: .failed, errorMessage: "Unsupported URL")
    }

    private func errorMessage(from handoff: DownieHandoff, sending task: DownloadTask) async -> String? {
        do {
            try await handoff.send(task)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// 比對整個任務的持久化內容；JSON 的鍵順序不固定，所以先解成字典
    private func decodedObject(_ data: Data) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }
}
