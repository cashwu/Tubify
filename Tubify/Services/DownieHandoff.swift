import AppKit

/// 把失敗任務的原連結交給 Downie 4，由它另外下載；Tubify 不追蹤結果，也不改動任務。
@MainActor
struct DownieHandoff {
    static let live = DownieHandoff(
        locateApp: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.charliemonroe.Downie-4") },
        open: { link, app in
            _ = try await NSWorkspace.shared.open([link], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        }
    )

    private let locateApp: () -> URL?
    private let open: (_ link: URL, _ app: URL) async throws -> Void

    init(locateApp: @escaping () -> URL?, open: @escaping (_ link: URL, _ app: URL) async throws -> Void) {
        self.locateApp = locateApp
        self.open = open
    }

    func canSend(_ task: DownloadTask) -> Bool {
        guard task.status == .failed,
              let host = Self.link(from: task.url)?.host,
              !YouTubeDirectConnection.isYouTubeHost(host) else { return false }
        return locateApp() != nil
    }

    func send(_ task: DownloadTask) async throws {
        do {
            guard let app = locateApp() else { throw HandoffError.appNotFound }
            guard let link = Self.link(from: task.url) else { throw URLError(.badURL) }
            try await open(link, app)
        } catch {
            TubifyLogger.general.error("無法送到 Downie: \(error.localizedDescription)")
            throw error
        }
    }

    private enum HandoffError: LocalizedError {
        case appNotFound

        var errorDescription: String? { "找不到 Downie 4。" }
    }

    /// 合法網址一字不變；其餘只轉換不合法的字元（網域轉成 punycode，其他部分用百分比編碼）。
    ///
    /// `URL(string:)` 會把含有不合法字元的那一段（path、query 等）裡既有的 `%XX` 編碼成 `%25XX`，所以要還原。
    /// 已知限制：不合法字元在另一段時，原有的 `%25XX` 會被還原成 `%XX`，因為極少見，不處理。
    private static func link(from string: String) -> URL? {
        if let url = URL(string: string, encodingInvalidCharacters: false) { return url }
        guard let encoded = URL(string: string)?.absoluteString else { return nil }
        return URL(string: encoded.replacing(/%25([0-9A-Fa-f]{2})/) { "%\($0.1)" })
    }
}
