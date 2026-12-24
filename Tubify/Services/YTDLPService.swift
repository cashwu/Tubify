import Foundation
import Darwin

/// 一次孤兒中間檔清理的結果，供測試觀察每條 return 路徑。
///
/// 清理的致命與非致命失敗都只寫日誌，而 `TubifyLogger` 是 `os.Logger`、`LogFileManager`
/// 寫入真實的 `~/Library/Logs/Tubify/`，兩者都無法在測試中斷言。沒有這個型別，
/// 「放棄整輪清理」這個事件本身就無法被驗收。
enum CleanupOutcome: Equatable {
    /// 判斷前提不成立，整輪清理放棄。
    enum AbandonReason: Equatable {
        /// 下載開始前的目錄快照取不到，無法證明候選檔是本次產生的
        case snapshotUnavailable
        /// 最終輸出路徑的父目錄與本次下載的輸出目錄不同
        case outputDirectoryMismatch
        /// 最終輸出檔不存在，或讀不到它的 content modification date
        case finalPathUnavailable
        /// 輸出目錄列舉失敗
        case directoryEnumerationFailed
    }

    case abandoned(AbandonReason)
    /// `deleted` 為成功刪除的檔名，`failed` 為屬性讀取失敗或 `unlink` 失敗而跳過的候選檔名。
    /// 被名稱層條件、型別檢查或 mtime 條件過濾掉的項目兩者皆不列入——它們不是處理失敗，
    /// 而是不符合候選資格。兩者皆為檔名而非完整路徑，且已排序。
    case completed(deleted: [String], failed: [String])
}

/// 線程安全的下載結果容器
final class DownloadResultHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var _outputPath: String?
    private var _errorLines: [String] = []
    private var _downloadedFiles: [String] = []
    private var _didRealDownload = false

    /// yt-dlp 是否回報此次實際下載了檔案（而非沿用下載目錄中既有的同名檔）
    var didRealDownload: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _didRealDownload
    }

    func markRealDownload() {
        lock.lock()
        defer { lock.unlock() }
        _didRealDownload = true
    }

    var outputPath: String? {
        lock.lock()
        defer { lock.unlock() }
        return _outputPath
    }

    var errorContext: String? {
        lock.lock()
        defer { lock.unlock() }
        guard !_errorLines.isEmpty else { return nil }
        return _errorLines.joined(separator: "\n")
    }

    var downloadedFiles: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _downloadedFiles
    }

    func setOutputPath(_ path: String) {
        lock.lock()
        defer { lock.unlock() }
        _outputPath = path
    }

    func appendError(_ error: String) {
        lock.lock()
        defer { lock.unlock() }
        _errorLines.append(error)
    }

    func addDownloadedFile(_ path: String) {
        lock.lock()
        defer { lock.unlock() }
        _downloadedFiles.append(path)
    }
}

/// 將 pipe 讀到的資料切成完整的行。
///
/// `FileHandle.readabilityHandler` 每次拿到的是任意大小的 chunk，行尾可能落在 chunk 中間。
/// 若直接對 chunk 做 `components(separatedBy:)`，一行會被拆成兩段 —— yt-dlp 的
/// `ERROR: [download] Got error: ...` 就曾因此被切成 `ERROR:` 與 `[download] Got error: ...`，
/// 導致真正的錯誤原因被丟棄。此類別保留未完成的尾段，直到讀到換行才輸出。
///
/// yt-dlp 的進度更新以 `\r` 結尾、一般訊息以 `\n` 結尾，兩者都視為行分隔。
///
/// 緩衝刻意在 `Data`（而非 `String`）層進行：多位元組字元同樣可能被切在 chunk 邊界，
/// 此時對半段位元組做 `String(data:encoding:.utf8)` 會得到 nil，整個 chunk 被丟棄
/// —— 中文標題的影片首當其衝。累積原始位元組、湊齊整行後才解碼可避免此問題。
/// 以位元組切行是安全的：UTF-8 的續位元組一律 ≥ 0x80，不會與 `\n`/`\r` 混淆。
final class LineBuffer {
    private static let newline: UInt8 = 0x0A
    private static let carriageReturn: UInt8 = 0x0D

    private var pending = Data()
    private let lock = NSLock()

    /// 餵入一段資料，回傳其中所有「已完成」的行（不含空行）。
    func feed(_ chunk: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }

        pending.append(chunk)
        // 尾端若不是換行，最後一段是不完整的行，留待下次。
        guard let lastSeparator = pending.lastIndex(where: Self.isSeparator) else {
            return []
        }
        let complete = pending[..<lastSeparator]
        pending = Data(pending[pending.index(after: lastSeparator)...])
        return complete
            .split(whereSeparator: Self.isSeparator)
            .compactMap { String(data: Data($0), encoding: .utf8) }
    }

    /// 取出殘留的最後一段（process 結束時呼叫，避免漏掉沒有換行結尾的輸出）。
    func flush() -> String? {
        lock.lock()
        defer { lock.unlock() }

        guard !pending.isEmpty else { return nil }
        let remainder = String(data: pending, encoding: .utf8)
        pending = Data()
        return remainder
    }

    private static func isSeparator(_ byte: UInt8) -> Bool {
        byte == newline || byte == carriageReturn
    }
}

/// yt-dlp 服務錯誤類型
enum YTDLPError: Error, LocalizedError {
    case notFound
    case executionFailed(String)
    case parseError(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notFound:
            return "找不到 yt-dlp。請確保已安裝 yt-dlp (brew install yt-dlp)"
        case .executionFailed(let message):
            return "執行 yt-dlp 失敗: \(message)"
        case .parseError(let message):
            return "解析輸出失敗: \(message)"
        case .cancelled:
            return "下載已取消"
        }
    }
}

enum YTDLPErrorClassification {
    case endedLive
    case other

    static func classify(_ message: String) -> YTDLPErrorClassification {
        if message.contains("This live event has ended.") {
            return .endedLive
        }
        return .other
    }
}

protocol YTDLPServiceProtocol {
    func download(
        taskId: UUID,
        url: String,
        commandTemplate: String,
        outputDirectory: String,
        subtitleSelection: SubtitleSelection?,
        audioSelection: AudioSelection?,
        onProgress: @escaping ProgressCallback
    ) async throws -> String

    /// 該任務最近一次下載回傳的檔案是否確定由該次下載產生。
    /// yt-dlp 沿用既有同名檔、或輸出路徑是從下載目錄猜測而來時為 false，此時檔案可能屬於其他任務或其他 App。
    func didProduceOutputFile(taskId: UUID) async -> Bool

    func cancel(taskId: UUID) async
}

/// 下載進度回調
typealias ProgressCallback = (Double) -> Void
typealias DownloadOperationID = UUID

/// yt-dlp 服務
actor YTDLPService {
    static let shared = YTDLPService(
        processEnvironmentProvider: { await YouTubeDirectConnection.shared.processEnvironment(for: $0) }
    )
    private static let pipeDrainTimeout: TimeInterval = 1

    /// yt-dlp player client 集合的單一事實來源：媒體選項查詢與下載範本注入都只從這裡取值。
    /// 併用 `default` 與 `web_embedded`：前者維持既有 format 覆蓋率，後者才會列出配音音軌。
    static let youtubePlayerClientArgumentValue = "youtube:player_client=default,web_embedded"
    static let youtubeExtractorArguments: [String] = ["--extractor-args", youtubePlayerClientArgumentValue]

    private let ytdlpPathProvider: (() async -> String?)?
    /// 每次啟動 yt-dlp 前依 URL 取得要加入的環境變數；nil 時不加入，測試因此不讀使用者的設定，也不連網。
    private let processEnvironmentProvider: (@Sendable (String) async -> [String: String])?
    private var runningProcesses: [DownloadOperationID: Process] = [:]
    private var activeDownloadOperations: [UUID: DownloadOperationID] = [:]
    /// 最近一次下載的輸出檔確定由該次下載產生的任務
    private var producedOutputTaskIDs: Set<UUID> = []
    private var cancelledOperationIDs: Set<DownloadOperationID> = []

    init(
        ytdlpPathProvider: (() async -> String?)? = nil,
        processEnvironmentProvider: (@Sendable (String) async -> [String: String])? = nil
    ) {
        self.ytdlpPathProvider = ytdlpPathProvider
        self.processEnvironmentProvider = processEnvironmentProvider
    }

    /// 尋找 yt-dlp 可執行檔路徑
    func findYTDLPPath() async -> String? {
        if let ytdlpPathProvider {
            return await ytdlpPathProvider()
        }

        let possiblePaths = [
            "/opt/homebrew/bin/yt-dlp",      // Apple Silicon Homebrew
            "/usr/local/bin/yt-dlp",          // Intel Homebrew
            "/usr/bin/yt-dlp"                 // 系統安裝
        ]

        for path in possiblePaths {
            if FileManager.default.fileExists(atPath: path) {
                TubifyLogger.ytdlp.info("找到 yt-dlp: \(path)")
                return path
            }
        }

        // 嘗試使用 which 指令
        if let whichPath = try? await executeCommand("/usr/bin/which", arguments: ["yt-dlp"]) {
            let trimmedPath = whichPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPath.isEmpty && FileManager.default.fileExists(atPath: trimmedPath) {
                TubifyLogger.ytdlp.info("透過 which 找到 yt-dlp: \(trimmedPath)")
                return trimmedPath
            }
        }

        TubifyLogger.ytdlp.error("找不到 yt-dlp")
        return nil
    }

    /// 執行指令並返回輸出
    private func executeCommand(_ command: String, arguments: [String]) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = arguments

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()
        process.waitUntilExit()

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// 下載影片
    ///
    /// 策略：先「不帶 cookies」下載——公開影片用此即可。失敗後在兩種情況下自動帶
    /// Safari cookies 重試：錯誤顯示需要登入（會員 / 年齡限制 / 私人影片 / 機器人驗證），
    /// 或 yt-dlp 回報 video-data HTTP 403。後者是 YouTube 對缺少 GVS PO Token 的匿名
    /// session 的封鎖（下載進行到一半才中斷），帶 cookies 可改走 HLS 而繞過。
    /// 整個流程全自動，使用者無需手動切換。
    ///
    /// 註：video-data 403 對不帶 cookies fallback 的 template 才做原地 backoff retry；
    /// 有 fallback 時直接切換 cookies，避免在註定失敗的指令上空轉。
    func download(
        taskId: UUID,
        url: String,
        commandTemplate: String,
        outputDirectory: String,
        subtitleSelection: SubtitleSelection? = nil,
        audioSelection: AudioSelection? = nil,
        onProgress: @escaping ProgressCallback
    ) async throws -> String {
        let operationID = beginDownloadOperation(taskId: taskId)
        defer { finishDownloadOperation(taskId: taskId, operationID: operationID) }

        // 如果有選擇特定音軌語言，修改 format 字串
        var template = commandTemplate
        if let audioSel = audioSelection, let lang = audioSel.selectedLanguage {
            template = injectAudioLanguage(into: template, language: lang)
            // 下載必須與媒體選項查詢使用同一組 player client，否則 [language=xx] 匹配不到任何
            // format。注入排在 cookies 處理之前，兩條 template 分支才都帶得到該引數。
            template = injectExtractorArgs(into: template)
            TubifyLogger.ytdlp.info("選擇音軌語言: \(lang)")
        }

        let hasCookies = SafariCookiesService.shared.commandNeedsSafariCookies(template)

        // 第一次嘗試：移除 cookies 參數（避免帶 cookies 觸發 YouTube 403）
        let firstTemplate = hasCookies
            ? SafariCookiesService.shared.removeSafariCookies(template)
            : template

        return try await executeDownloadWithSubtitleFallback(
            taskId: taskId,
            url: url,
            firstTemplate: firstTemplate,
            cookieTemplateProvider: hasCookies ? { SafariCookiesService.shared.transformCommand(template) } : nil,
            outputDirectory: outputDirectory,
            subtitleSelection: subtitleSelection,
            onProgress: onProgress,
            operationID: operationID
        )
    }

    /// 下載影片；自動字幕失敗時依序退回：帶 cookies 重試 → 略過自動字幕。
    /// 上傳字幕被 HTTP 429 限流時直接略過該字幕。
    ///
    /// YouTube 常以 HTTP 429 拒絕匿名的自動翻譯字幕請求（帶登入 cookies 則可通過），
    /// 而 yt-dlp 抓字幕失敗會中止整支影片。字幕在影片之前下載，因此重跑幾乎不浪費下載量。
    /// 上傳字幕的 429 是整個 IP 被限流，實測帶 cookies 也無效，因此不走 cookies 重試。
    /// 只有確認為字幕的錯誤才會移除字幕；影片本身的錯誤保留字幕重試，最終仍失敗就拋出。
    func executeDownloadWithSubtitleFallback(
        taskId: UUID,
        url: String,
        firstTemplate: String,
        cookieTemplateProvider: (() -> String?)?,
        outputDirectory: String,
        subtitleSelection: SubtitleSelection?,
        onProgress: @escaping ProgressCallback,
        operationID: DownloadOperationID? = nil
    ) async throws -> String {
        // 整次下載最多導出一次 cookies；快取是否已建立也代表 cookies 是否已被嘗試過
        var cachedCookieTemplate: String??
        let cookieProvider: (() -> String?)? = cookieTemplateProvider.map { provider in
            {
                if cachedCookieTemplate == nil {
                    cachedCookieTemplate = .some(provider())
                }
                return cachedCookieTemplate ?? nil
            }
        }

        // 所有重跑共用下載開始前的快照，失敗輪次留下的中間檔才會在最後成功時被清理
        let directorySnapshot = directoryEntryNames(outputDirectory)
        let runFlow = { [self] (template: String, cookieProvider: (() -> String?)?, selection: SubtitleSelection?) in
            try await executeDownloadFlow(
                taskId: taskId,
                url: url,
                firstTemplate: template,
                cookieTemplateProvider: cookieProvider,
                outputDirectory: outputDirectory,
                subtitleSelection: selection,
                onProgress: onProgress,
                operationID: operationID,
                directorySnapshot: .some(directorySnapshot)
            )
        }
        let isAutomaticFailure = { (error: YTDLPError, selection: SubtitleSelection?) in
            !Self.failedAutomaticLanguages(in: error, among: selection?.automaticLanguages ?? []).isEmpty
        }
        let isSkippableSubtitleFailure = { (error: YTDLPError, selection: SubtitleSelection?) in
            isAutomaticFailure(error, selection)
                || !Self.rateLimitedUploadedLanguages(in: error, among: selection?.selectedLanguages ?? []).isEmpty
        }

        do {
            return try await runFlow(firstTemplate, cookieProvider, subtitleSelection)
        } catch let error as YTDLPError where isSkippableSubtitleFailure(error, subtitleSelection) {
            guard let subtitleSelection else { throw error }
            var lastFailure = error

            // 第一輪已因登入或 403 改帶 cookies 時，字幕失敗就發生在 cookies 指令上，重跑同一條指令無益
            let firstFlowCookieTemplate = cachedCookieTemplate
            let firstFlowUsedCookies = firstFlowCookieTemplate != nil
            if !firstFlowUsedCookies, isAutomaticFailure(error, subtitleSelection), let cookieTemplate = cookieProvider?() {
                TubifyLogger.ytdlp.info("自動字幕下載失敗，改帶 Safari cookies 重試: \(url)")
                do {
                    return try await runFlow(cookieTemplate, nil, subtitleSelection)
                } catch let retryError as YTDLPError where isSkippableSubtitleFailure(retryError, subtitleSelection) {
                    TubifyLogger.ytdlp.warning("帶 cookies 重試仍無法下載字幕: \(url)")
                    lastFailure = retryError
                } catch let retryError as YTDLPError {
                    if case .cancelled = retryError { throw retryError }
                    // 字幕在影片之前寫入，此時失敗的是影片本身，不能當成字幕失敗而移除字幕。
                    // 保留字幕選擇以原流程重跑：yt-dlp 會沿用已存在的字幕檔而不再請求，
                    // 字幕也才能與影片一起套用 --remove-chapters 等裁切
                    TubifyLogger.ytdlp.warning("帶 cookies 重試時影片下載失敗，保留字幕以原流程重試: \(retryError.localizedDescription)")
                    do {
                        return try await runFlow(firstTemplate, cookieProvider, subtitleSelection)
                    } catch let rerunError as YTDLPError where isSkippableSubtitleFailure(rerunError, subtitleSelection) {
                        // 字幕檔沒能寫出（cookies 指令在寫字幕前就失敗），只能略過該字幕
                        lastFailure = rerunError
                    }
                }
            }

            // 影片本身需要 cookies 時直接帶 cookies，省去一次注定失敗的匿名嘗試
            let fallbackCookieTemplate = firstFlowCookieTemplate ?? nil
            // 每輪只移除錯誤指名的字幕，其餘保留：已寫出的字幕檔會被沿用，才能與影片一起裁切。
            // 每輪至少移除一個 key，因此最多重跑「已選字幕數量」次
            var remainingSelection: SubtitleSelection? = subtitleSelection
            while true {
                let failedAutomatic = Self.failedAutomaticLanguages(
                    in: lastFailure,
                    among: remainingSelection?.automaticLanguages ?? []
                )
                let failedUploaded = Self.rateLimitedUploadedLanguages(
                    in: lastFailure,
                    among: remainingSelection?.selectedLanguages ?? []
                )
                remainingSelection = remainingSelection?.removing(automatic: failedAutomatic, uploaded: failedUploaded)
                let skipped = (failedUploaded + failedAutomatic).joined(separator: ", ")
                TubifyLogger.ytdlp.warning("字幕下載失敗，略過 \(skipped) 後重新下載: \(url)")
                LogFileManager.shared.logDownloadError(
                    taskId: taskId,
                    error: "字幕下載失敗，略過 \(skipped): \(lastFailure.localizedDescription)"
                )
                do {
                    if let fallbackCookieTemplate {
                        return try await runFlow(fallbackCookieTemplate, nil, remainingSelection)
                    }
                    return try await runFlow(firstTemplate, cookieProvider, remainingSelection)
                } catch let rerunError as YTDLPError where isSkippableSubtitleFailure(rerunError, remainingSelection) {
                    lastFailure = rerunError
                }
            }
        }
    }

    /// 錯誤中被 yt-dlp 指名下載失敗的自動字幕 key（`Unable to download video subtitles for '<key>'`）
    static func failedAutomaticLanguages(in error: YTDLPError, among automaticLanguages: [String]) -> [String] {
        failedSubtitleLanguages(in: error, among: automaticLanguages, reason: "")
    }

    /// 錯誤中被 yt-dlp 指名因 HTTP 429 下載失敗的上傳字幕 key。
    /// 只認 429：其他上傳字幕錯誤（例如 404）代表字幕本身有問題，維持原本的失敗行為
    static func rateLimitedUploadedLanguages(in error: YTDLPError, among uploadedLanguages: [String]) -> [String] {
        failedSubtitleLanguages(in: error, among: uploadedLanguages, reason: ": HTTP Error 429")
    }

    /// 錯誤中被 yt-dlp 指名下載失敗、且失敗原因以 reason 開頭的字幕 key
    private static func failedSubtitleLanguages(in error: YTDLPError, among languages: [String], reason: String) -> [String] {
        guard case .executionFailed(let message) = error else { return [] }
        return languages.filter {
            message.contains("Unable to download video subtitles for '\($0)'\(reason)")
        }
    }

    /// 執行完整下載流程：可切換 cookies 時，登入錯誤與 video-data 403 都直接改帶 cookies 重試；
    /// 沒有 cookies fallback 時，video-data 403 才在同一個 template 內做 backoff retry。
    func executeDownloadFlow(
        taskId: UUID,
        url: String,
        firstTemplate: String,
        cookieTemplateProvider: (() -> String?)?,
        outputDirectory: String,
        subtitleSelection: SubtitleSelection?,
        onProgress: @escaping ProgressCallback,
        attemptExecutor: ((String) async throws -> String)? = nil,
        sleeper: ((UInt64) async throws -> Void)? = nil,
        cancellationProbe: (() -> Bool)? = nil,
        operationID: DownloadOperationID? = nil,
        cleanupObserver: ((CleanupOutcome) -> Void)? = nil,
        directorySnapshot: Set<String>?? = nil
    ) async throws -> String {
        let flowOperationID = operationID ?? UUID()

        // 快照必須在第一個 attempt 之前取得：孤兒中間檔是本次呼叫的某個 attempt 產生的，
        // 一定不在快照中，而下載開始前就存在的第三方 partial 檔一定在。
        // 同一次下載會重跑多次流程時由呼叫端傳入共用快照，前幾輪留下的中間檔才會被清理。
        let preexistingEntryNames = directorySnapshot ?? directoryEntryNames(outputDirectory)
        let executeAttempt = attemptExecutor ?? { [self] processedTemplate in
            try await executeDownload(
                taskId: taskId,
                operationID: flowOperationID,
                url: url,
                processedTemplate: processedTemplate,
                outputDirectory: outputDirectory,
                subtitleSelection: subtitleSelection,
                onProgress: onProgress
            )
        }

        let outputPath: String
        do {
            outputPath = try await executeWithTransient403Retries(
                taskId: taskId,
                operationID: flowOperationID,
                template: firstTemplate,
                // 有 cookies fallback 時，video-data 403 靠 backoff 重試同一條指令也不會成功，
                // 直接把錯誤交給下方 catch 切換 cookies。
                allowTransient403Retries: cookieTemplateProvider == nil,
                executeAttempt: executeAttempt,
                sleeper: sleeper,
                cancellationProbe: cancellationProbe
            )
        } catch let error as YTDLPError {
            guard let cookieTemplateProvider, Self.shouldRetryWithCookies(error) else {
                throw error
            }

            if let cookieTemplate = cookieTemplateProvider() {
                TubifyLogger.ytdlp.info("下載失敗（疑似需要登入或缺少 PO Token），改用 Safari cookies 重試: \(url)")
                TubifyLogger.cookies.info("轉換 Safari cookies 文件後重試")
                outputPath = try await executeWithTransient403Retries(
                    taskId: taskId,
                    operationID: flowOperationID,
                    template: cookieTemplate,
                    allowTransient403Retries: true,
                    executeAttempt: executeAttempt,
                    sleeper: sleeper,
                    cancellationProbe: cancellationProbe
                )
            } else {
                // 導出失敗，多半是缺少完整磁碟存取權限。登入類錯誤重試無益，直接拋出；
                // video-data 403 仍可能是暫時性的，退回原 template 補做 backoff，
                // 不因 cookies 不可用而連帶失去這層韌性。
                TubifyLogger.cookies.error("Safari cookies 導出失敗（請確認已授予完整磁碟存取權限）")
                guard Self.isDownloadVideoData403(error) else { throw error }

                TubifyLogger.ytdlp.info("無 cookies 可用，改以原指令重試 video-data 403: \(url)")
                outputPath = try await executeWithTransient403Retries(
                    taskId: taskId,
                    operationID: flowOperationID,
                    template: firstTemplate,
                    allowTransient403Retries: true,
                    executeAttempt: executeAttempt,
                    sleeper: sleeper,
                    cancellationProbe: cancellationProbe
                )
            }
        }

        // 單一成功出口：三條成功路徑共用這段收尾。放在 executeDownload 內會在每個 attempt
        // 後執行，可能刪掉當前 attempt 正在使用的續傳檔。
        cleanupOrphanedPartFiles(
            finalPath: outputPath,
            outputDirectory: outputDirectory,
            preexistingEntryNames: preexistingEntryNames,
            taskId: taskId,
            observer: cleanupObserver
        )
        return outputPath
    }

    /// 目錄直接內容的檔名集合；失敗時回傳 nil。
    private func directoryEntryNames(_ directory: String) -> Set<String>? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            return nil
        }
        return Set(names)
    }

    /// 候選中間檔的形態：去掉 `<stem>.` 前綴後的剩餘部分必須整體符合此式。
    ///
    /// 只比對 `<stem>.` 前綴並不足夠——最終檔為 `Lecture 1.mp4` 時，另一個任務的
    /// `Lecture 1.5.f401.mp4.part` 同樣以 `Lecture 1.` 開頭，但其剩餘部分 `5.f401.mp4.part`
    /// 不符合此式而被排除。
    private static let orphanRemainderPattern = try? NSRegularExpression(
        pattern: "^(f[0-9]+\\.)?[A-Za-z0-9]{1,5}\\.(part|ytdl|part-Frag[0-9]+)$"
    )

    private static func matchesOrphanRemainder(_ remainder: String) -> Bool {
        guard let regex = orphanRemainderPattern else { return false }
        let range = NSRange(remainder.startIndex..., in: remainder)
        return regex.firstMatch(in: remainder, range: range) != nil
    }

    /// 清除本次下載較早失敗 attempt 留下的孤兒中間檔。
    ///
    /// 跨 process 重試會啟動另一個 yt-dlp process，而 yt-dlp 只清理自己該次 process 用到的
    /// 中間檔。當重試選中不同格式時，前一個 attempt 的 partial 檔既不會被續傳也不會被刪除。
    ///
    /// 下載目錄是共用的（多個並行任務，預設 `~/Downloads` 也是瀏覽器的下載目的地），因此
    /// 刪除條件刻意設計得很窄：寧可漏刪也不可誤刪。任何失敗都只記錄日誌，不改變下載結果。
    private func cleanupOrphanedPartFiles(
        finalPath: String,
        outputDirectory: String,
        preexistingEntryNames: Set<String>?,
        taskId: UUID,
        observer: ((CleanupOutcome) -> Void)?
    ) {
        func abandon(_ reason: CleanupOutcome.AbandonReason, _ message: String) {
            TubifyLogger.ytdlp.warning("清理孤兒中間檔放棄 taskId=\(taskId.uuidString) 原因=\(String(describing: reason)): \(message)")
            observer?(.abandoned(reason))
        }

        // 快照取不到就無法證明候選檔是本次產生的
        guard let preexistingEntryNames else {
            return abandon(.snapshotUnavailable, "下載開始前的目錄快照取得失敗")
        }

        let finalURL = URL(fileURLWithPath: finalPath)
        let parentDirectory = finalURL.deletingLastPathComponent()
        // 列舉目錄取自 finalPath 的 parent，避免 stem 與列舉範圍來自不同來源
        guard parentDirectory.standardizedFileURL.path
            == URL(fileURLWithPath: outputDirectory).standardizedFileURL.path else {
            return abandon(.outputDirectoryMismatch, "最終輸出路徑不在本次下載的輸出目錄內: \(finalPath)")
        }

        guard FileManager.default.fileExists(atPath: finalPath),
              let finalModifiedAt = try? finalURL.resourceValues(forKeys: [.contentModificationDateKey])
                  .contentModificationDate else {
            return abandon(.finalPathUnavailable, "最終輸出檔不存在或無法讀取 mtime: \(finalPath)")
        }

        guard let entryNames = directoryEntryNames(parentDirectory.path) else {
            return abandon(.directoryEnumerationFailed, "輸出目錄列舉失敗: \(parentDirectory.path)")
        }

        let finalName = finalURL.lastPathComponent
        let stemPrefix = finalURL.deletingPathExtension().lastPathComponent + "."
        var deleted: [String] = []
        var failed: [String] = []

        for name in entryNames {
            // 名稱層條件：不在快照中、以 <stem>. 為前綴、剩餘部分符合中間檔形態。
            // path != finalPath 是 defence-in-depth——最終輸出檔的剩餘部分恰為單一副檔名而
            // 不含點，形態比對已必然排除它。
            guard !preexistingEntryNames.contains(name),
                  name.hasPrefix(stemPrefix),
                  Self.matchesOrphanRemainder(String(name.dropFirst(stemPrefix.count))),
                  name != finalName else {
                continue
            }

            // 型別與 mtime 來自同一次 getattrlist，必須一併讀取：拆成兩條分支時，排在前面的
            // 型別檢查會完全遮蔽後者，使 mtime 讀取失敗成為不可達的死分支。
            // 另刻意新建 URL 而非取用 contentsOfDirectory(at:includingPropertiesForKeys:)
            // 的預取快取——預取值會把判定與 unlink 之間的窗口擴大到整個迴圈。
            let candidateURL = URL(fileURLWithPath: parentDirectory.path + "/" + name)
            guard let values = try? candidateURL.resourceValues(
                forKeys: [.isRegularFileKey, .contentModificationDateKey]
            ), let isRegularFile = values.isRegularFile,
               let modifiedAt = values.contentModificationDate else {
                TubifyLogger.ytdlp.warning("清理孤兒中間檔略過 taskId=\(taskId.uuidString) 檔名=\(name): 屬性讀取失敗")
                failed.append(name)
                continue
            }

            // 型別檢查是提早排除，不是最終保證；「對任何目錄一律失敗」由下方的 unlink 承擔
            guard isRegularFile, modifiedAt < finalModifiedAt else { continue }

            // unlink 對任何目錄一律以 EPERM 失敗（與是否為空無關）且不 follow symbolic link，
            // 因此即使路徑在型別檢查之後被替換成目錄，該目錄也不會被移除。
            // removeItem 會遞迴刪除，rmdir 則會刪掉空目錄，兩者都沒有這個保證。
            if unlink(candidateURL.path) == 0 {
                TubifyLogger.ytdlp.info("清理孤兒中間檔 taskId=\(taskId.uuidString) 已刪除=\(name)")
                deleted.append(name)
            } else {
                // 立即擷取：errno 會被後續任何系統呼叫覆寫，不能依賴日誌插值的求值順序
                let unlinkErrno = errno
                TubifyLogger.ytdlp.warning("清理孤兒中間檔略過 taskId=\(taskId.uuidString) 檔名=\(name): unlink 失敗 errno=\(unlinkErrno)")
                failed.append(name)
            }
        }

        // contentsOfDirectory 的回傳順序在 APFS 上既非建立順序也非字典序，排序後才能被
        // 相等性斷言穩定比較
        observer?(.completed(deleted: deleted.sorted(), failed: failed.sorted()))
    }

    /// 對單一 processed template 執行最多一次 initial attempt 與三次 target 403 retry。
    /// `allowTransient403Retries` 為 false 時不做 403 backoff，首次失敗即拋出。
    private func executeWithTransient403Retries(
        taskId: UUID,
        operationID: DownloadOperationID,
        template: String,
        allowTransient403Retries: Bool,
        executeAttempt: (String) async throws -> String,
        sleeper: ((UInt64) async throws -> Void)?,
        cancellationProbe: (() -> Bool)?
    ) async throws -> String {
        let retryDelays: [UInt64] = allowTransient403Retries
            ? [2_000_000_000, 5_000_000_000, 10_000_000_000]
            : []
        let sleepSlice: (UInt64) async throws -> Void = sleeper ?? { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        }

        for attempt in 0...retryDelays.count {
            guard !isCancelled(taskId: taskId, operationID: operationID, cancellationProbe: cancellationProbe) else {
                throw YTDLPError.cancelled
            }

            do {
                let outputPath = try await executeAttempt(template)
                guard !isCancelled(taskId: taskId, operationID: operationID, cancellationProbe: cancellationProbe) else {
                    throw YTDLPError.cancelled
                }
                return outputPath
            } catch let error as YTDLPError {
                guard Self.isRetryableDownload403(error), attempt < retryDelays.count else {
                    throw error
                }

                let retryNumber = attempt + 1
                let delay = retryDelays[attempt]
                TubifyLogger.ytdlp.info(
                    "403 retry taskId=\(taskId.uuidString) retry=\(retryNumber)/\(retryDelays.count) delay=\(Double(delay) / 1_000_000_000) seconds"
                )
                try await waitForRetry(
                    taskId: taskId,
                    operationID: operationID,
                    delay: delay,
                    sleeper: sleepSlice,
                    cancellationProbe: cancellationProbe
                )
            }
        }

        throw YTDLPError.executionFailed("403 retry policy exhausted without an error")
    }

    /// 以不超過 100 ms 的 async slices 等待 retry，並在每個 slice 後觀察取消。
    private func waitForRetry(
        taskId: UUID,
        operationID: DownloadOperationID,
        delay: UInt64,
        sleeper: (UInt64) async throws -> Void,
        cancellationProbe: (() -> Bool)?
    ) async throws {
        let maxSlice: UInt64 = 100_000_000
        var remaining = delay

        while remaining > 0 {
            let slice = min(remaining, maxSlice)
            do {
                try await sleeper(slice)
            } catch {
                throw YTDLPError.cancelled
            }
            guard !isCancelled(taskId: taskId, operationID: operationID, cancellationProbe: cancellationProbe) else {
                throw YTDLPError.cancelled
            }
            remaining -= slice
        }
    }

    private func isCancelled(
        taskId: UUID,
        operationID: DownloadOperationID,
        cancellationProbe: (() -> Bool)?
    ) -> Bool {
        if let activeOperationID = activeDownloadOperations[taskId], activeOperationID != operationID {
            return true
        }
        return cancelledOperationIDs.contains(operationID) || (cancellationProbe?() ?? false)
    }

    private static func drainPipes(
        _ outputPipe: FileHandle,
        _ errorPipe: FileHandle,
        deadline: Date
    ) -> (output: Data, error: Data) {
        let fileDescriptors = [outputPipe.fileDescriptor, errorPipe.fileDescriptor]
        let originalFlags = fileDescriptors.map { fcntl($0, F_GETFL) }
        guard originalFlags.allSatisfy({ $0 >= 0 }) else {
            return (Data(), Data())
        }

        for (fileDescriptor, flags) in zip(fileDescriptors, originalFlags) {
            guard fcntl(fileDescriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                for (restoreDescriptor, restoreFlags) in zip(fileDescriptors, originalFlags) {
                    _ = fcntl(restoreDescriptor, F_SETFL, restoreFlags)
                }
                return (Data(), Data())
            }
        }
        defer {
            for (fileDescriptor, flags) in zip(fileDescriptors, originalFlags) {
                _ = fcntl(fileDescriptor, F_SETFL, flags)
            }
        }

        var data = [Data(), Data()]
        var open = [true, true]
        var nextIndex = 0
        var isInitialRead = true
        var buffer = [UInt8](repeating: 0, count: 8192)

        while isInitialRead || Date().timeIntervalSince(deadline) < 0 {
            var descriptors = fileDescriptors.enumerated().map { index, fileDescriptor in
                pollfd(
                    fd: open[index] ? fileDescriptor : -1,
                    events: Int16(POLLIN | POLLHUP | POLLERR),
                    revents: 0
                )
            }

            if !isInitialRead {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { break }
                let timeoutMilliseconds = max(1, Int32((remaining * 1_000).rounded(.up)))
                let pollResult = descriptors.withUnsafeMutableBufferPointer {
                    Darwin.poll($0.baseAddress, nfds_t($0.count), timeoutMilliseconds)
                }
                if pollResult == 0 {
                    break
                }
                if pollResult < 0 && errno != EINTR {
                    break
                }
            }

            for offset in 0..<fileDescriptors.count {
                let index = (nextIndex + offset) % fileDescriptors.count
                guard open[index] else { continue }
                let events = descriptors[index].revents
                if events & Int16(POLLNVAL) != 0 {
                    open[index] = false
                    continue
                }
                guard isInitialRead || events & Int16(POLLIN | POLLHUP | POLLERR) != 0 else {
                    continue
                }

                let bytesRead = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(fileDescriptors[index], bytes.baseAddress, bytes.count)
                }
                if bytesRead > 0 {
                    data[index].append(contentsOf: buffer[..<bytesRead])
                } else if bytesRead == 0 {
                    open[index] = false
                } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                    open[index] = false
                }
            }

            isInitialRead = false
            nextIndex = (nextIndex + 1) % fileDescriptors.count
            if !open.contains(true) { break }
        }

        return (data[0], data[1])
    }

    /// 判斷 stderr 的一行是否為值得保留的錯誤訊息。
    ///
    /// 除了 yt-dlp 的 `ERROR:` 前綴，也認得下載器自己的失敗訊息
    /// （如 `[download] Got error: ... Giving up after 10 retries`），這類訊息不含大寫 ERROR，
    /// 卻往往是唯一說明失敗原因的一行。
    ///
    /// 只有前綴而無內容的 `ERROR:` 會被忽略，避免它蓋掉後續有意義的訊息。
    static func isErrorLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }

        if trimmed.hasPrefix("ERROR:") {
            // "ERROR:" 後面沒有任何內容時不具診斷價值
            return !trimmed.dropFirst("ERROR:".count).trimmingCharacters(in: .whitespaces).isEmpty
        }
        if trimmed.contains("ERROR") { return true }

        let lowered = trimmed.lowercased()
        return lowered.contains("got error:") || lowered.contains("giving up after")
    }

    /// 判斷是否該改帶 Safari cookies 重試：需要登入，或 video-data 403（缺少 GVS PO Token）。
    static func shouldRetryWithCookies(_ error: YTDLPError) -> Bool {
        indicatesLoginRequired(error) || isDownloadVideoData403(error)
    }

    /// 判斷下載錯誤是否可能因「需要登入」而起
    /// 公開影片不帶 cookies 即可成功，因此只在錯誤訊息含登入相關訊號時才視為需登入
    static func indicatesLoginRequired(_ error: YTDLPError) -> Bool {
        guard case .executionFailed(let message) = error else { return false }
        return indicatesLoginRequired(message: message)
    }

    /// 訊號清單的單一事實來源。媒體選項查詢的錯誤型別是 `MetadataError.fetchFailed(String)`，
    /// 無法共用 `YTDLPError` 版本，因此以訊息字串作為共用入口。
    static func indicatesLoginRequired(message: String) -> Bool {
        let lowered = message.lowercased()
        // 僅匹配明確的「需登入」訊號，避免如 "account" 之類過於寬鬆的字串
        // 誤判公開影片的其他錯誤，反而把它推回會觸發 403 的帶 cookies 路徑
        let loginSignals = [
            "sign in",
            "log in",
            "login required",
            "logged-in",
            "logged in",
            "members-only",
            "members only",
            "available to this channel's members",
            "join this channel",
            "private video",
            "this video is private",
            "age-restricted",
            "confirm your age",
            "confirm you're not a bot",
            // yt-dlp 在多數需登入的網站（Instagram 等）會建議改用 cookies；
            // 以此通用提示作為帶 cookies 重試的訊號。
            "use --cookies",
            "--cookies-from-browser",
            "empty media response"
        ]
        return loginSignals.contains { lowered.contains($0) }
    }

    private static let videoData403Marker = "unable to download video data: HTTP Error 403: Forbidden"

    /// 匹配 yt-dlp 回報的 video-data HTTP 403，不論 yt-dlp 自身是否已放棄重試。
    /// 這類 403 現多為缺少 GVS PO Token 所致，是帶 cookies 重試的訊號。
    static func isDownloadVideoData403(_ error: YTDLPError) -> Bool {
        guard case .executionFailed(let message) = error else { return false }
        return message.contains(videoData403Marker)
    }

    /// 只匹配值得原地 backoff 重試的 video-data HTTP 403（yt-dlp 尚未自行放棄）。
    static func isRetryableDownload403(_ error: YTDLPError) -> Bool {
        guard case .executionFailed(let message) = error else { return false }
        return message.contains(videoData403Marker) && !message.contains("Giving up after")
    }

    /// 實際執行一次 yt-dlp 下載（template 已完成音軌與 cookies 處理）
    private func executeDownload(
        taskId: UUID,
        operationID: DownloadOperationID,
        url: String,
        processedTemplate: String,
        outputDirectory: String,
        subtitleSelection: SubtitleSelection?,
        onProgress: @escaping ProgressCallback
    ) async throws -> String {
        guard let ytdlpPath = await findYTDLPPath() else {
            throw YTDLPError.notFound
        }

        // 解析命令模板
        let command = processedTemplate.replacingOccurrences(of: "$youtubeUrl", with: url)
        let arguments = parseCommandArguments(command)

        // 加入輸出路徑參數
        var finalArguments = arguments
        if !finalArguments.contains("-o") && !finalArguments.contains("--output") {
            finalArguments.append("-o")
            finalArguments.append("\(outputDirectory)/%(title)s.%(ext)s")
        }

        // 確保有 --newline 參數以便解析進度
        if !finalArguments.contains("--newline") {
            finalArguments.append("--newline")
        }

        // 強制啟用進度輸出（當 stdout 被 pipe 時，yt-dlp 預設會禁用進度）
        if !finalArguments.contains("--progress") && !finalArguments.contains("--no-progress") {
            finalArguments.append("--progress")
        }

        // 加入 --print 參數，讓 yt-dlp 在下載完成後輸出最終檔案路徑
        // 使用特殊前綴以便識別
        finalArguments.append("--print")
        finalArguments.append("after_move:FINAL_PATH:%(filepath)s")
        // 一併輸出此次是否實際下載；同名檔已存在時 yt-dlp 會直接沿用而回報 False
        finalArguments.append("--print")
        finalArguments.append("after_move:REAL_DOWNLOAD:%(__real_download)s")

        // 加入字幕下載參數（如果有選擇字幕）
        // 自動字幕與影片同一次下載，才能沿用 cookies 等設定，並套用 --sponsorblock-remove 等裁切
        if let selection = subtitleSelection {
            let languages = selection.allLanguages
            if !selection.selectedLanguages.isEmpty {
                finalArguments.append("--write-sub")
            }
            if !selection.automaticLanguages.isEmpty {
                finalArguments.append("--write-auto-subs")
            }
            if !languages.isEmpty {
                finalArguments.append("--sub-lang")
                finalArguments.append(languages.joined(separator: ","))
                finalArguments.append("--sub-format")
                finalArguments.append("srt")
                TubifyLogger.ytdlp.info("下載字幕: \(languages.joined(separator: ", "))")
            }
        }

        LogFileManager.shared.logDownloadStart(url: url, taskId: taskId)
        TubifyLogger.ytdlp.info("開始下載: \(url)")
        LogFileManager.shared.logDownloadCommand(
            taskId: taskId,
            command: "\(ytdlpPath) \(finalArguments.joined(separator: " "))"
        )

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ytdlpPath)
        process.arguments = finalArguments
        process.currentDirectoryURL = URL(fileURLWithPath: outputDirectory)

        // 設定環境變數，確保子進程可以找到 ffmpeg 等工具
        // macOS app 從 Finder 啟動時不會繼承 shell 的 PATH
        var environment = ProcessInfo.processInfo.environment
        let additionalPaths = ["/opt/homebrew/bin", "/usr/local/bin"]
        if let existingPath = environment["PATH"] {
            environment["PATH"] = additionalPaths.joined(separator: ":") + ":" + existingPath
        } else {
            environment["PATH"] = additionalPaths.joined(separator: ":") + ":/usr/bin:/bin"
        }
        // 禁用 Python 輸出緩衝，確保 yt-dlp 的進度輸出能即時傳送
        // 當 stdout 被 pipe 時，Python 預設使用塊緩衝，導致進度無法即時更新
        environment["PYTHONUNBUFFERED"] = "1"
        // 必須在登記 runningProcesses 之前取得：登記後才 await，這期間取消會對尚未啟動的 Process 呼叫 terminate() 而當掉
        if let processEnvironmentProvider {
            environment.merge(await processEnvironmentProvider(url)) { _, new in new }
        }
        process.environment = environment

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        // 儲存 process 以便取消
        runningProcesses[operationID] = process

        // 使用線程安全的容器來儲存結果
        let resultHolder = DownloadResultHolder()

        let handleLine: (String, Bool) -> Void = { [weak self] line, isStderr in
            LogFileManager.shared.logYTDLPRawOutput(
                taskId: taskId,
                source: isStderr ? "stderr" : "stdout",
                output: line
            )

            // 先嘗試解析進度（yt-dlp 常把進度寫到 stderr）
            if let progress = self?.parseProgress(from: line) {
                // 記錄進度更新（用於診斷）
                if progress < 0.01 || progress > 0.99 || Int(progress * 100) % 25 == 0 {
                    TubifyLogger.ytdlp.info("進度更新: \(Int(progress * 100))%")
                }
                Task { @MainActor in
                    onProgress(progress)
                }
                return
            }

            // 解析輸出檔案路徑
            // 優先使用 --print 輸出的 FINAL_PATH（最可靠）
            if line.hasPrefix("FINAL_PATH:") {
                let path = String(line.dropFirst("FINAL_PATH:".count))
                TubifyLogger.ytdlp.info("從 --print 取得最終路徑: \(path)")
                resultHolder.setOutputPath(path)
            } else if line == "REAL_DOWNLOAD:True" {
                resultHolder.markRealDownload()
            } else if line.contains("[download] Destination:") {
                let path = line.replacingOccurrences(of: "[download] Destination: ", with: "")
                resultHolder.addDownloadedFile(path)
                // 只有在還沒有設定 outputPath 時才設定（FINAL_PATH 優先）
                if resultHolder.outputPath == nil {
                    resultHolder.setOutputPath(path)
                }
            } else if line.contains("[Merger] Merging formats into") {
                let path = line.replacingOccurrences(of: "[Merger] Merging formats into \"", with: "")
                    .replacingOccurrences(of: "\"", with: "")
                // 只有在還沒有設定 outputPath 時才設定（FINAL_PATH 優先）
                if resultHolder.outputPath == nil {
                    resultHolder.setOutputPath(path)
                }
            }

            if isStderr, Self.isErrorLine(line) {
                resultHolder.appendError(line)
            }
        }

        // 處理輸出（stdout / stderr）
        // 各自使用獨立的 LineBuffer，確保跨 chunk 的行不會被切斷。
        let pipeProcessingLock = NSLock()
        let outputBuffer = LineBuffer()
        let errorBuffer = LineBuffer()

        let processData: (Data, LineBuffer, Bool) -> Void = { data, buffer, isStderr in
            for line in buffer.feed(data) {
                handleLine(line, isStderr)
            }
        }

        // 直接把原始位元組交給 LineBuffer，由它湊齊整行後才解碼
        outputPipe.fileHandleForReading.readabilityHandler = { handle in
            pipeProcessingLock.lock()
            defer { pipeProcessingLock.unlock() }

            let data = handle.availableData
            guard !data.isEmpty else { return }
            processData(data, outputBuffer, false)
        }

        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            pipeProcessingLock.lock()
            defer { pipeProcessingLock.unlock() }

            let data = handle.availableData
            guard !data.isEmpty else { return }
            processData(data, errorBuffer, true)
        }

        do {
            // 在 process.run() 前再次檢查，避免取消後啟動新的 yt-dlp process。
            if isCancelled(taskId: taskId, operationID: operationID, cancellationProbe: nil) {
                throw YTDLPError.cancelled
            }
            try process.run()
        } catch {
            if error is YTDLPError {
                runningProcesses.removeValue(forKey: operationID)
                throw error
            }
            runningProcesses.removeValue(forKey: operationID)
            throw YTDLPError.executionFailed(error.localizedDescription)
        }

        // 使用非阻塞方式等待進程完成，以允許並行下載
        let terminationStatus = await withCheckedContinuation { continuation in
            process.terminationHandler = { process in
                continuation.resume(returning: process.terminationStatus)
            }
        }

        // 清理
        outputPipe.fileHandleForReading.readabilityHandler = nil
        errorPipe.fileHandleForReading.readabilityHandler = nil

        // handler 停止後先 bounded drain pipe，確保 terminationHandler 先執行時仍不會遺失尾端輸出，
        // 同時避免殘留 writer 讓 actor 無限等待 EOF。
        pipeProcessingLock.withLock {
            let drainDeadline = Date().addingTimeInterval(Self.pipeDrainTimeout)
            let remaining = Self.drainPipes(
                outputPipe.fileHandleForReading,
                errorPipe.fileHandleForReading,
                deadline: drainDeadline
            )
            processData(remaining.output, outputBuffer, false)
            processData(remaining.error, errorBuffer, true)

            // 補上沒有換行結尾的最後一行（yt-dlp 失敗時的 ERROR 常落在這裡）
            if let remainder = outputBuffer.flush() {
                handleLine(remainder, false)
            }
            if let remainder = errorBuffer.flush() {
                handleLine(remainder, true)
            }
            outputPipe.fileHandleForReading.closeFile()
            errorPipe.fileHandleForReading.closeFile()
        }
        runningProcesses.removeValue(forKey: operationID)

        // Process 結束後再次檢查，避免 stale operation 在成功結果路徑回傳。
        if isCancelled(taskId: taskId, operationID: operationID, cancellationProbe: nil) {
            throw YTDLPError.cancelled
        }

        // 檢查結果
        if terminationStatus != 0 {
            let errorMessage = resultHolder.errorContext ?? "未知錯誤 (退出碼: \(terminationStatus))"
            LogFileManager.shared.logDownloadError(taskId: taskId, error: errorMessage)
            throw YTDLPError.executionFailed(errorMessage)
        }

        // 檢查是否有未合併的分離檔案（音視頻分離但合併失敗）
        // yt-dlp 合併成功後會自動刪除分離檔案，所以我們檢查這些檔案是否仍存在
        let downloadedFiles = resultHolder.downloadedFiles
        // 字幕檔不需要合併，應排除在檢查之外
        let subtitleExtensions: Set<String> = ["srt", "vtt", "ass", "ssa", "sub", "sbv", "ttml"]
        let existingMediaFiles = downloadedFiles.filter { path in
            let ext = (path as NSString).pathExtension.lowercased()
            return !subtitleExtensions.contains(ext) && FileManager.default.fileExists(atPath: path)
        }
        // 如果下載了多個媒體檔案且都還存在，表示合併失敗
        // 正常情況：純音訊下載只有 1 個檔案，合併成功後分離檔案會被刪除也只剩 1 個
        if existingMediaFiles.count > 1 {
            // 合併失敗，清理所有分離檔案
            TubifyLogger.ytdlp.error("偵測到未合併的音視頻檔案，清理分離檔案: \(existingMediaFiles)")
            for file in existingMediaFiles {
                try? FileManager.default.removeItem(atPath: file)
            }
            let errorMessage = "音視頻合併失敗，請確認 ffmpeg 已正確安裝（brew install ffmpeg）"
            LogFileManager.shared.logDownloadError(taskId: taskId, error: errorMessage)
            throw YTDLPError.executionFailed(errorMessage)
        }

        if let finalPath = resultHolder.outputPath {
            // 驗證檔案存在
            if FileManager.default.fileExists(atPath: finalPath) {
                LogFileManager.shared.logDownloadComplete(taskId: taskId, outputPath: finalPath)
                if resultHolder.didRealDownload {
                    producedOutputTaskIDs.insert(taskId)
                }
                return finalPath
            } else {
                TubifyLogger.ytdlp.warning("輸出路徑不存在，嘗試尋找替代檔案: \(finalPath)")
            }
        }

        // Fallback: 如果 --print 和解析都失敗，嘗試用 title 模式尋找
        // 這是最後的手段，只找最近 60 秒內修改的檔案
        let dirURL = URL(fileURLWithPath: outputDirectory)
        let now = Date()
        let recentThreshold: TimeInterval = 60  // 只找最近 60 秒內的檔案

        if let files = try? FileManager.default.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            // 只找最近修改的媒體檔案（排除 .part 和字幕檔）
            let mediaExtensions: Set<String> = ["mp4", "mkv", "webm", "m4a", "mp3", "mov"]
            let recentMediaFile = files
                .filter { url in
                    let ext = url.pathExtension.lowercased()
                    return mediaExtensions.contains(ext)
                }
                .compactMap { url -> (URL, Date)? in
                    guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                          now.timeIntervalSince(date) < recentThreshold else {
                        return nil
                    }
                    return (url, date)
                }
                .sorted { $0.1 > $1.1 }
                .first?.0

            if let file = recentMediaFile {
                let path = file.path
                TubifyLogger.ytdlp.warning("使用 fallback 找到檔案: \(path)")
                LogFileManager.shared.logDownloadComplete(taskId: taskId, outputPath: path)
                return path
            }
        }

        throw YTDLPError.parseError("無法確定輸出檔案路徑。請確認下載是否成功完成。")
    }

    func didProduceOutputFile(taskId: UUID) -> Bool {
        producedOutputTaskIDs.contains(taskId)
    }

    /// 取消下載
    func cancel(taskId: UUID) {
        guard let operationID = activeDownloadOperations[taskId] else { return }
        cancelOperation(operationID)
        TubifyLogger.ytdlp.info("已取消下載: \(taskId.uuidString)")
    }

    private func beginDownloadOperation(taskId: UUID) -> DownloadOperationID {
        let operationID = UUID()
        producedOutputTaskIDs.remove(taskId)
        if let previousOperationID = activeDownloadOperations[taskId] {
            cancelOperation(previousOperationID)
        }
        activeDownloadOperations[taskId] = operationID
        return operationID
    }

    private func cancelOperation(_ operationID: DownloadOperationID) {
        cancelledOperationIDs.insert(operationID)
        if let process = runningProcesses[operationID] {
            process.terminate()
            runningProcesses.removeValue(forKey: operationID)
        }
    }

    private func finishDownloadOperation(taskId: UUID, operationID: DownloadOperationID) {
        cancelledOperationIDs.remove(operationID)
        guard activeDownloadOperations[taskId] == operationID else { return }
        activeDownloadOperations.removeValue(forKey: taskId)
    }

    /// 解析命令參數
    private func parseCommandArguments(_ command: String) -> [String] {
        var arguments: [String] = []
        var current = ""
        var inQuotes = false
        var quoteChar: Character = "\""

        for char in command {
            if char == "\"" || char == "'" {
                if inQuotes && char == quoteChar {
                    inQuotes = false
                } else if !inQuotes {
                    inQuotes = true
                    quoteChar = char
                } else {
                    current.append(char)
                }
            } else if char == " " && !inQuotes {
                if !current.isEmpty {
                    arguments.append(current)
                    current = ""
                }
            } else {
                current.append(char)
            }
        }

        if !current.isEmpty {
            arguments.append(current)
        }

        // 移除 yt-dlp 本身（如果存在）
        if let first = arguments.first, first.contains("yt-dlp") {
            arguments.removeFirst()
        }

        return arguments
    }

    /// 解析進度（nonisolated 因為不需要訪問 actor 狀態）
    nonisolated private func parseProgress(from line: String) -> Double? {
        // 格式: [download]  45.2% of 100.00MiB at 5.00MiB/s ETA 00:11
        let pattern = #"\[download\]\s+(\d+\.?\d*)%"#

        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else {
            return nil
        }

        let percentString = String(line[range])
        guard let percent = Double(percentString) else { return nil }

        return percent / 100.0
    }

    /// 在指令範本尾端補上指定 player client 的 `--extractor-args`。
    /// 範本已自帶該引數時原樣回傳：使用者設定優先於本注入。
    nonisolated private func injectExtractorArgs(into template: String) -> String {
        let tokens = template.split(separator: " ").map(String.init)
        let alreadyPresent = tokens.contains {
            $0 == "--extractor-args" || $0.hasPrefix("--extractor-args=")
        }
        guard !alreadyPresent else {
            TubifyLogger.ytdlp.info("範本已含 extractor args，略過注入")
            return template
        }

        return template + " --extractor-args \"" + Self.youtubePlayerClientArgumentValue + "\""
    }

    /// 將音軌語言選擇注入到 format 字串中
    /// 例如: "-f bv+ba" -> "-f bv+ba[language=ja]"
    /// 範本完全不含 -f／--format 時，補上一組已受限的預設 format
    nonisolated private func injectAudioLanguage(into template: String, language: String) -> String {
        // 尋找 -f 或 --format 參數及其值
        // 常見格式:
        // -f "bv[ext=mp4]+ba[ext=m4a]"
        // -f bv+ba
        // --format "bestvideo+bestaudio"

        var result = template

        // 用正則表達式找到 -f 或 --format 參數
        let patterns = [
            #"(-f\s+)"([^"]+)""#,           // -f "..."
            #"(-f\s+)'([^']+)'"#,           // -f '...'
            #"(--format\s+)"([^"]+)""#,     // --format "..."
            #"(--format\s+)'([^']+)'"#,     // --format '...'
            #"(-f\s+)(\S+)"#,               // -f value (無引號)
            #"(--format\s+)(\S+)"#          // --format value (無引號)
        ]

        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               let match = regex.firstMatch(in: result, range: NSRange(result.startIndex..., in: result)) {

                let prefixRange = Range(match.range(at: 1), in: result)!
                let formatRange = Range(match.range(at: 2), in: result)!
                let prefix = String(result[prefixRange])
                let formatValue = String(result[formatRange])

                // 修改 format 值，加入語言選擇
                let modifiedFormat = injectLanguageIntoFormat(formatValue, language: language)

                // 重建字串
                let fullMatchRange = Range(match.range, in: result)!
                let quoteChar = pattern.contains("\"") ? "\"" : (pattern.contains("'") ? "'" : "")
                let replacement = "\(prefix)\(quoteChar)\(modifiedFormat)\(quoteChar)"
                result = result.replacingCharacters(in: fullMatchRange, with: replacement)

                TubifyLogger.ytdlp.debug("修改 format: \(formatValue) -> \(modifiedFormat)")
                return result
            }
        }

        // 範本沒有 format 參數：補上一組已受限的預設，否則 yt-dlp 會自行挑選原聲音軌
        let fallbackFormat = "bv*+ba[language=\(language)]/b[language=\(language)]"
        TubifyLogger.ytdlp.debug("範本不含 format 參數，補上: \(fallbackFormat)")
        return result + " -f \"" + fallbackFormat + "\""
    }

    /// 在 format 字串中注入語言選擇
    /// 例如: "bv*+ba/b" -> "bv*+ba[language=ja]/b[language=ja]"
    ///
    /// 每一個 alternative 都必須帶上語言限制：留下任何未受限的 alternative，該語言的 format
    /// 不存在時 yt-dlp 會靜默改用其他語言完成下載，使用者拿不到任何訊號。
    nonisolated private func injectLanguageIntoFormat(_ format: String, language: String) -> String {
        // 切分層級由外而內：`,` 是獨立下載群組、`/` 是 alternative、`+` 是組成部分。
        // 中括號內的分隔字元屬於 format 過濾條件（例如 `[format_note*=A/B]`），不參與切分。
        let groups = splitOutsideBrackets(format, separator: ",").map { group in
            splitOutsideBrackets(group, separator: "/").map { alternative in
                var parts = splitOutsideBrackets(alternative, separator: "+")
                // yt-dlp 慣例為 `video+audio`，語言限制因此落在最後一個組成部分；
                // 單一 part 的 alternative（例如 `b`）本身就承載音訊，同樣落上限制。
                if let lastIndex = parts.indices.last {
                    parts[lastIndex] += "[language=\(language)]"
                }
                return parts.joined(separator: "+")
            }.joined(separator: "/")
        }

        return groups.joined(separator: ",")
    }

    /// 以不位於 `[` 與 `]` 之間的 `separator` 切分字串。
    nonisolated private func splitOutsideBrackets(_ value: String, separator: Character) -> [String] {
        var segments: [String] = []
        var current = ""
        var bracketDepth = 0

        for character in value {
            switch character {
            case "[":
                bracketDepth += 1
                current.append(character)
            case "]":
                // 括號不成對的範本不該讓深度變成負數而使其後的分隔字元全部失效
                bracketDepth = max(0, bracketDepth - 1)
                current.append(character)
            case separator where bracketDepth == 0:
                segments.append(current)
                current = ""
            default:
                current.append(character)
            }
        }

        segments.append(current)
        return segments
    }
}

extension YTDLPService: YTDLPServiceProtocol {}
