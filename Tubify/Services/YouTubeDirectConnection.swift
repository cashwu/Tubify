import Foundation
import Network

/// 決定每次啟動 yt-dlp 時是否走直接連線，並提供所需的直連 proxy。
///
/// 系統 DNS 可能把 YouTube 導到國外的代理 IP，而 yt-dlp 沒有指定 DNS 的選項，但支援 proxy。
/// 因此在 `127.0.0.1` 執行一個自行以 DoH 查真實 IP 的 `CONNECT` proxy，再以環境變數交給 yt-dlp。
actor YouTubeDirectConnection {
    static let shared = YouTubeDirectConnection(
        isEnabled: {
            UserDefaults.standard.object(forKey: AppSettingsKeys.youtubeDirectConnection) as? Bool
                ?? AppSettingsDefaults.youtubeDirectConnection
        },
        resolveAddresses: { try await resolveOverHTTPS($0) },
        log: { LogFileManager.shared.writeToFile($0) }
    )

    /// 回傳主機的 IPv4 位址；查不到時回傳空陣列或拋錯。
    typealias AddressResolver = @Sendable (_ host: String) async throws -> [String]

    struct Timing: Sendable {
        var lookup: Duration = .seconds(3)
        /// 每個 IP 的連線上限。查詢加上最多 3 個 IP 合計 12 秒，須低於 yt-dlp 預設 20 秒的 socket timeout。
        var connect: Duration = .seconds(3)
        var listenerStart: Duration = .seconds(3)
        /// 事前檢查失敗後，直接走原路徑、不再查詢的時間。
        var failureMemory: Duration = .seconds(60)
    }

    private static let youtubeDomains = ["youtube.com", "youtu.be", "youtube-nocookie.com"]

    private let isEnabled: @Sendable () -> Bool
    private let resolveAddresses: AddressResolver
    private let timing: Timing
    private let makeListener: @Sendable () throws -> NWListener
    private let log: @Sendable (String) -> Void

    private var lastLookupFailure: ContinuousClock.Instant?
    private var proxy: (listener: NWListener, startup: Task<UInt16?, Never>)?

    init(
        isEnabled: @escaping @Sendable () -> Bool,
        resolveAddresses: @escaping AddressResolver,
        timing: Timing = Timing(),
        makeListener: @escaping @Sendable () throws -> NWListener = { try YouTubeDirectConnection.loopbackListener() },
        log: @escaping @Sendable (String) -> Void
    ) {
        self.isEnabled = isEnabled
        self.resolveAddresses = resolveAddresses
        self.timing = timing
        self.makeListener = makeListener
        self.log = log
    }

    /// 啟動 yt-dlp 前要加入的環境變數；空字典代表走原路徑。
    func processEnvironment(for url: String) async -> [String: String] {
        guard isEnabled(), Self.isYouTubeHost(URL(string: url)?.host) else { return [:] }

        if let lastLookupFailure, lastLookupFailure.duration(to: .now) < timing.failureMemory {
            return originalRoute(for: url, reason: "先前查詢曾失敗，暫不重試")
        }
        guard await canLookUpYouTube() else {
            lastLookupFailure = .now
            return originalRoute(for: url, reason: "查詢失敗")
        }
        guard let port = await proxyPort() else {
            return originalRoute(for: url, reason: "直連 proxy 無法啟動")
        }

        // 使用者的 --proxy 可能覆蓋環境變數，所以只能說「提供」
        log("提供直接連線 - URL: \(url)")
        let address = "http://127.0.0.1:\(port)"
        // ffmpeg 只讀 http_proxy，連 HTTPS 也是
        return ["https_proxy": address, "http_proxy": address, "no_proxy": "localhost,127.0.0.1,::1"]
    }

    private func originalRoute(for url: String, reason: String) -> [String: String] {
        log("走原路徑（\(reason)） - URL: \(url)")
        return [:]
    }

    private static func isYouTubeHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return youtubeDomains.contains { host == $0 || host.hasSuffix(".\($0)") }
    }

    private func canLookUpYouTube() async -> Bool {
        let (resolveAddresses, limit) = (resolveAddresses, timing.lookup)
        // 用獨立的 Task，呼叫端被取消時才不會被當成查詢失敗而記住
        let addresses = await Task {
            await firstResult(within: limit) { try await resolveAddresses("www.youtube.com") }
        }.value
        return addresses?.isEmpty == false
    }

    // MARK: - 直連 proxy 的生命週期

    /// 可用的 proxy 埠；正在啟動時等待同一次啟動，已失效時重新啟動，啟動失敗時回傳 nil。
    private func proxyPort() async -> UInt16? {
        if let proxy, !proxy.listener.isUsable {
            proxy.listener.cancel()
            self.proxy = nil
        }
        if proxy == nil {
            guard let listener = try? makeListener() else { return nil }
            proxy = (listener, startup(of: listener))
        }
        guard let (listener, startup) = proxy else { return nil }

        let port = await startup.value
        guard port != nil, listener.state == .ready else {
            // 等待期間可能已有其他呼叫換成新的 listener，只清掉自己等的那一個
            if proxy?.listener === listener { proxy = nil }
            listener.cancel()
            return nil
        }
        return port
    }

    private func startup(of listener: NWListener) -> Task<UInt16?, Never> {
        let (resolveAddresses, timing) = (resolveAddresses, timing)
        let (states, continuation) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.newConnectionHandler = { client in
            Task(priority: .userInitiated) {
                await ProxyTunnel(client: client, resolveAddresses: resolveAddresses, timing: timing).run()
            }
        }
        listener.start(queue: proxyQueue)

        return Task {
            await firstResult(within: timing.listenerStart) {
                for await state in states where state != .setup {
                    guard state == .ready, let port = listener.port else { break }
                    return port.rawValue
                }
                throw ProxyError.unavailable
            }
        }
    }

    /// 只綁定 `127.0.0.1`，避免區域網路上的其他裝置能使用這個 proxy。
    static func loopbackListener() throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        return try NWListener(using: parameters)
    }

    // MARK: - DoH

    /// 不使用系統 proxy，也不留快取。
    private static let dohSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private static func resolveOverHTTPS(_ host: String) async throws -> [String] {
        // 直接用 IP，查詢本身才不需要經過系統 DNS
        var components = URLComponents(string: "https://1.1.1.1/dns-query")!
        components.queryItems = [URLQueryItem(name: "name", value: host), URLQueryItem(name: "type", value: "A")]
        var request = URLRequest(url: components.url!)
        request.setValue("application/dns-json", forHTTPHeaderField: "Accept")

        let (data, response) = try await dohSession.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try addresses(fromDoHResponse: data)
    }

    /// 取出 DoH JSON 回應中的 A 紀錄；回應代表查詢失敗時回傳空陣列。
    static func addresses(fromDoHResponse data: Data) throws -> [String] {
        struct Response: Decodable {
            struct Record: Decodable {
                let type: Int
                let data: String
            }
            let status: Int
            let answer: [Record]?

            enum CodingKeys: String, CodingKey {
                case status = "Status"
                case answer = "Answer"
            }
        }

        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.status == 0 else { return [] }
        let addressRecordType = 1
        return (response.answer ?? []).filter { $0.type == addressRecordType }.map(\.data)
    }
}

// MARK: - 轉送

private enum ProxyError: Error {
    case unavailable
}

private let proxyQueue = DispatchQueue(label: "com.tubify.direct-connection-proxy", qos: .userInitiated)

/// 一條經過直連 proxy 的連線，從讀取 `CONNECT` 到兩端都關閉。
private struct ProxyTunnel: Sendable {
    let client: NWConnection
    let resolveAddresses: YouTubeDirectConnection.AddressResolver
    let timing: YouTubeDirectConnection.Timing

    private static let maximumRequestLength = 16 * 1024
    private static let maximumAddressCount = 3

    func run() async {
        defer { client.cancel() }
        client.start(queue: proxyQueue)
        guard let request = await readRequest() else { return }

        // 視窗最小化時 App Nap 會節流轉送。每條連線各自持有，全部結束後系統就會恢復
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "轉送 YouTube 下載連線"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }

        guard let upstream = await connect(to: request) else {
            _ = await client.sendAll(Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        defer { upstream.cancel() }

        // 從這裡開始 client 收到的都屬於上游內容，出錯時只能關閉連線
        guard await client.sendAll(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)),
              request.remainder.isEmpty ? true : await upstream.sendAll(request.remainder) else { return }

        await withTaskGroup(of: Void.self) { group in
            group.addTask { await forward(from: client, to: upstream) }
            group.addTask { await forward(from: upstream, to: client) }
            // 任一方向結束就關閉兩端，另一個方向等待中的 receive 會因此返回
            await group.next()
            client.cancel()
            upstream.cancel()
        }
    }

    private struct Request {
        let host: String
        let port: NWEndpoint.Port
        /// 緊接在標頭後面、已經屬於上游的內容。
        let remainder: Data
    }

    /// 不是完整且有效的 `CONNECT` 時回傳 nil。
    private func readRequest() async -> Request? {
        let method = Data("CONNECT ".utf8)
        var buffer = Data()
        while buffer.count < Self.maximumRequestLength {
            let (data, isEnd) = await client.receiveChunk()
            buffer += data
            // 一看出不是 CONNECT 就關閉，不等標頭結束：TLS 等其他協定可能永遠不會送出空行
            guard buffer.prefix(method.count) == method.prefix(buffer.count) else { return nil }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                return parse(header: buffer[..<end.lowerBound], remainder: Data(buffer[end.upperBound...]))
            }
            if isEnd { return nil }
        }
        return nil
    }

    private func parse(header: Data, remainder: Data) -> Request? {
        let requestLine = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n")[0]
        let parts = requestLine.split(separator: " ")
        guard parts.count == 3, let separator = parts[1].lastIndex(of: ":"),
              let port = UInt16(parts[1][parts[1].index(after: separator)...]).flatMap(NWEndpoint.Port.init(rawValue:)),
              port != .any else { return nil }
        let host = String(parts[1][..<separator])
        return host.isEmpty ? nil : Request(host: host, port: port, remainder: remainder)
    }

    /// 依序嘗試 DoH 查到的位址；不改用系統 DNS，否則會連回被改寫的 IP。
    private func connect(to request: Request) async -> NWConnection? {
        // 冒號代表 IPv6 位址
        guard IPv4Address(request.host) == nil, !request.host.contains(":") else { return nil }

        let addresses = await firstResult(within: timing.lookup) { try await resolveAddresses(request.host) } ?? []
        for address in addresses.compactMap({ IPv4Address($0) }).prefix(Self.maximumAddressCount) {
            let parameters = NWParameters.tcp
            parameters.preferNoProxies = true
            let connection = NWConnection(host: .ipv4(address), port: request.port, using: parameters)
            if await isConnected(connection) { return connection }
            connection.cancel()
        }
        return nil
    }

    private func isConnected(_ connection: NWConnection) async -> Bool {
        let (states, continuation) = AsyncStream.makeStream(of: NWConnection.State.self)
        connection.stateUpdateHandler = { continuation.yield($0) }
        connection.start(queue: proxyQueue)
        return await firstResult(within: timing.connect) {
            for await state in states {
                switch state {
                case .setup, .preparing: continue
                // preferNoProxies 只是優先直連，連不上時系統仍可能改走 proxy
                case .ready: return await !connection.usedProxy()
                // .waiting 代表被拒絕或沒有路徑；直接換下一個位址，不等系統重試
                default: return false
                }
            }
            return false
        } ?? false
    }

    /// 單向轉送，直到來源結束或任一端出錯。等送出完成才再讀取，避免快的一端把資料堆在記憶體。
    private func forward(from source: NWConnection, to destination: NWConnection) async {
        while true {
            let (data, isEnd) = await source.receiveChunk()
            if !data.isEmpty, await !destination.sendAll(data) { return }
            if isEnd { return }
        }
    }
}

private extension NWListener {
    /// 還沒失效：正在啟動或可以接受連線。
    var isUsable: Bool { state == .setup || state == .ready }
}

private extension NWConnection {
    /// `isEnd` 為 true 代表對方已關閉或連線出錯，之後不會再有資料。
    func receiveChunk() async -> (data: Data, isEnd: Bool) {
        await withCheckedContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, isComplete, error in
                continuation.resume(returning: (data ?? Data(), isComplete || error != nil))
            }
        }
    }

    /// 連線是否經過 proxy；取不到報告時視為經過。
    func usedProxy() async -> Bool {
        await withCheckedContinuation { continuation in
            requestEstablishmentReport(queue: proxyQueue) { continuation.resume(returning: $0?.usedProxy ?? true) }
        }
    }

    func sendAll(_ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            send(content: data, completion: .contentProcessed { continuation.resume(returning: $0 == nil) })
        }
    }
}

/// 在時間上限內取得結果；逾時或拋錯時回傳 nil。
///
/// 不用 task group：它返回前會等所有子工作結束，不理會取消的工作會讓上限失效。
private func firstResult<Value: Sendable>(
    within limit: Duration,
    of operation: @escaping @Sendable () async throws -> Value
) async -> Value? {
    let (results, continuation) = AsyncStream.makeStream(of: Value?.self)
    let work = Task {
        let result = try? await operation()
        continuation.yield(result)
    }
    let timer = Task {
        try? await Task.sleep(for: limit)
        continuation.yield(nil)
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    for await result in results { return result }
    return nil
}
