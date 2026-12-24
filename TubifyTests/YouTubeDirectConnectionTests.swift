import CryptoKit
import Network
import XCTest
@testable import Tubify

/// 直連 proxy 測試。編號 E1～E11、E20～E23 對應 docs/design/2026-12-24-youtube-direct-connection.md §5。
///
/// 上游是測試自己開的 loopback listener，解析結果一律注入，不連網。
/// DoH 的實際連線、「不使用系統 proxy」與背景活動（`beginActivity`）的開始與釋放不在涵蓋範圍內。
final class YouTubeDirectConnectionTests: XCTestCase {

    private static let watchURL = "https://www.youtube.com/watch?v=aqz-KE-bpKQ"

    // MARK: - 決定路徑

    func testE1_DisabledSwitchDoesNothing() async {
        let resolver = StubResolver { _ in ["127.0.0.1"] }
        let log = Recorder<String>()
        let connection = makeConnection(isEnabled: { false }, resolver: resolver, log: log)

        let environment = await connection.processEnvironment(for: Self.watchURL)

        XCTAssertEqual(environment, [:])
        XCTAssertEqual(resolver.hosts, [])
        XCTAssertEqual(log.values, [])
    }

    func testE2_YouTubeHostsGetProxyEnvironment() async throws {
        let urls = [
            Self.watchURL,
            "https://youtu.be/aqz-KE-bpKQ",
            "https://www.youtube.com/live/aqz-KE-bpKQ",
            "https://www.youtube-nocookie.com/embed/aqz-KE-bpKQ",
            "https://www.youtube.com/@channelname",
            "https://m.youtube.com/watch?v=aqz-KE-bpKQ",
            "https://WWW.YOUTUBE.COM/watch?v=aqz-KE-bpKQ"
        ]
        let resolver = StubResolver { _ in ["127.0.0.1"] }
        let log = Recorder<String>()
        let connection = makeConnection(resolver: resolver, log: log)

        for url in urls {
            let environment = await connection.processEnvironment(for: url)
            let port = try XCTUnwrap(proxyPort(in: environment), url)
            XCTAssertEqual(environment, [
                "https_proxy": "http://127.0.0.1:\(port)",
                "http_proxy": "http://127.0.0.1:\(port)",
                "no_proxy": "localhost,127.0.0.1,::1"
            ], url)
            XCTAssertNoThrow(try TestSocket(connectingTo: port), url)
        }

        XCTAssertEqual(log.values.count, urls.count)
        XCTAssertTrue(log.values.allSatisfy { $0.contains("提供直接連線") }, "\(log.values)")
        XCTAssertEqual(Set(resolver.hosts), ["www.youtube.com"])
    }

    func testE3_OtherHostsKeepOriginalRoute() async {
        let resolver = StubResolver { _ in ["127.0.0.1"] }
        let log = Recorder<String>()
        let connection = makeConnection(resolver: resolver, log: log)

        for url in ["https://x.com/a", "https://notyoutube.com/watch?v=1", "https://example.com/?u=youtube.com"] {
            let environment = await connection.processEnvironment(for: url)
            XCTAssertEqual(environment, [:], url)
        }

        XCTAssertEqual(resolver.hosts, [])
        XCTAssertEqual(log.values, [])
    }

    func testE4_FailedLookupKeepsOriginalRoute() async {
        let failures: [(String, YouTubeDirectConnection.AddressResolver)] = [
            ("拋錯", { _ in throw URLError(.cannotConnectToHost) }),
            ("空陣列", { _ in [] }),
            ("沒有回應", { _ in await Self.neverResponds() })
        ]

        for (name, failure) in failures {
            let log = Recorder<String>()
            let connection = makeConnection(resolver: StubResolver(failure), log: log)

            let start = ContinuousClock.now
            let environment = await connection.processEnvironment(for: Self.watchURL)

            XCTAssertEqual(environment, [:], name)
            XCTAssertLessThan(start.duration(to: .now), .seconds(2), name)
            XCTAssertEqual(log.values.count, 1, name)
            XCTAssertTrue(log.values.allSatisfy { $0.contains("走原路徑") && $0.contains("查詢失敗") }, "\(log.values)")
        }
    }

    func testE5_FailedLookupIsRememberedForLimitedTime() async throws {
        let isBroken = Recorder<Bool>()
        isBroken.append(true)
        let resolver = StubResolver { _ in isBroken.values.last! ? [] : ["127.0.0.1"] }
        let log = Recorder<String>()
        let connection = makeConnection(resolver: resolver, failureMemory: .seconds(1), log: log)

        let failed = await connection.processEnvironment(for: Self.watchURL)
        isBroken.append(false)
        let remembered = await connection.processEnvironment(for: Self.watchURL)
        XCTAssertEqual(failed, [:])
        XCTAssertEqual(remembered, [:])
        XCTAssertEqual(resolver.hosts.count, 1)
        XCTAssertTrue(log.values.last?.contains("曾失敗") == true, "\(log.values)")

        try await Task.sleep(for: .milliseconds(1100))
        let recovered = await connection.processEnvironment(for: Self.watchURL)
        XCTAssertNotNil(proxyPort(in: recovered))
    }

    /// 呼叫端的 Task 被取消不是查詢失敗；若記進失敗記憶，之後 60 秒內的其他下載都會走原路徑。
    func testCancelledCallerDoesNotCountAsLookupFailure() async {
        let resolver = StubResolver { _ in
            try await Task.sleep(for: .milliseconds(100))
            return ["127.0.0.1"]
        }
        let connection = makeConnection(resolver: resolver)

        let cancelled = Task { await connection.processEnvironment(for: Self.watchURL) }
        cancelled.cancel()
        _ = await cancelled.value
        let next = await connection.processEnvironment(for: Self.watchURL)

        XCTAssertNotNil(proxyPort(in: next))
    }

    func testE20_SwitchingOffKeepsRunningTransfer() async throws {
        let isEnabled = Recorder<Bool>()
        isEnabled.append(true)
        let resumeUpstream = DispatchSemaphore(value: 0)
        let upstream = try Upstream { socket, _ in
            socket.send(Data("first".utf8))
            _ = resumeUpstream.wait(timeout: .now() + 5)
            socket.send(Data("second".utf8))
        }
        let connection = makeConnection(isEnabled: { isEnabled.values.last! })
        let port = try await proxyPort(of: connection)

        let client = try openTunnel(through: port, to: upstream)
        XCTAssertEqual(client.read(count: 5), Data("first".utf8))
        isEnabled.append(false)
        let environment = await connection.processEnvironment(for: Self.watchURL)
        resumeUpstream.signal()

        XCTAssertEqual(environment, [:])
        XCTAssertEqual(client.readToEnd().data, Data("second".utf8))
    }

    // MARK: - proxy 的生命週期

    func testE21_ListenerFailureFallsBackAndRetriesNextTime() async throws {
        let occupied = try TestSocket.listening()
        let attempts = Recorder<NWListener>()
        let log = Recorder<String>()
        let connection = makeConnection(log: log) {
            let listener: NWListener
            if attempts.values.isEmpty {
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(
                    host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: occupied.localPort)!
                )
                listener = try NWListener(using: parameters)
            } else {
                listener = try YouTubeDirectConnection.loopbackListener()
            }
            attempts.append(listener)
            return listener
        }

        let start = ContinuousClock.now
        let first = await connection.processEnvironment(for: Self.watchURL)
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(first, [:])
        XCTAssertTrue(log.values.last?.contains("proxy 無法啟動") == true, "\(log.values)")

        let second = await connection.processEnvironment(for: Self.watchURL)
        XCTAssertNotNil(proxyPort(in: second))
        XCTAssertEqual(attempts.values.count, 2)
    }

    /// 建立 listener 就拋錯時不套用失敗記憶，下一次呼叫立即重試。
    func testListenerCreationErrorFallsBackAndRetriesNextTime() async throws {
        let attempts = Recorder<Void>()
        let log = Recorder<String>()
        let connection = makeConnection(log: log, makeListener: {
            attempts.append(())
            if attempts.values.count == 1 { throw URLError(.cannotConnectToHost) }
            return try YouTubeDirectConnection.loopbackListener()
        })

        let first = await connection.processEnvironment(for: Self.watchURL)
        XCTAssertEqual(first, [:])
        XCTAssertTrue(log.values.last?.contains("proxy 無法啟動") == true, "\(log.values)")

        let second = await connection.processEnvironment(for: Self.watchURL)
        XCTAssertNotNil(proxyPort(in: second))
        XCTAssertEqual(attempts.values.count, 2)
    }

    func testE22_ConcurrentCallsShareListenerAndCancelledListenerIsReplaced() async throws {
        let listeners = Recorder<NWListener>()
        let connection = makeConnection(makeListener: {
            let listener = try YouTubeDirectConnection.loopbackListener()
            listeners.append(listener)
            return listener
        })

        let environments = await withTaskGroup(of: [String: String].self) { group in
            for _ in 0..<5 {
                group.addTask { await connection.processEnvironment(for: Self.watchURL) }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        let ports = environments.compactMap(proxyPort(in:))
        XCTAssertEqual(ports.count, 5)
        XCTAssertEqual(Set(ports).count, 1)
        XCTAssertEqual(listeners.values.count, 1)

        let listener = try XCTUnwrap(listeners.values.first)
        listener.cancel()
        let deadline = ContinuousClock.now + .seconds(2)
        while listener.state != .cancelled, .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(listener.state, .cancelled)

        let newPort = try await proxyPort(of: connection)
        XCTAssertNoThrow(try TestSocket(connectingTo: newPort))
        XCTAssertEqual(listeners.values.count, 2)
    }

    func testE23_ListenerIsBoundToLoopback() throws {
        let listener = try YouTubeDirectConnection.loopbackListener()
        XCTAssertEqual(listener.parameters.requiredLocalEndpoint, .hostPort(host: .ipv4(.loopback), port: .any))
    }

    // MARK: - 轉送

    func testE6_ConnectForwardsToResolvedAddress() async throws {
        let upstream = try Upstream { socket, _ in socket.send(Data("hello from upstream".utf8)) }
        let resolver = StubResolver { _ in ["127.0.0.1"] }
        let port = try await proxyPort(of: makeConnection(resolver: resolver))

        let client = try openTunnel(through: port, to: upstream)

        XCTAssertEqual(client.readToEnd().data, Data("hello from upstream".utf8))
        XCTAssertEqual(resolver.hosts, ["www.youtube.com", "media.test"])
    }

    func testSplitRequestHeaderAndFollowingBytesReachUpstream() async throws {
        let upstream = try Upstream { socket, _ in socket.send(Data("ok".utf8)) }
        let port = try await proxyPort(of: makeConnection())

        let client = try TestSocket(connectingTo: port)
        client.send(Data("CON".utf8))
        // 沒有間隔時兩段可能被合併成一次讀取
        try await Task.sleep(for: .milliseconds(100))
        client.send(Data("NECT media.test:\(upstream.port) HTTP/1.1\r\n\r\n\(upstream.token)\n".utf8))

        XCTAssertTrue(client.readLine().hasPrefix("HTTP/1.1 200 "))
        XCTAssertEqual(client.readLine(), "\r\n")
        XCTAssertEqual(client.readToEnd().data, Data("ok".utf8))
    }

    func testE7_NonConnectRequestIsClosedWithoutUpstream() async throws {
        let upstream = try Upstream { _, _ in }
        let resolver = StubResolver { _ in ["127.0.0.1"] }
        let port = try await proxyPort(of: makeConnection(resolver: resolver))

        // 第二種的目標寫法和 CONNECT 相同，只有檢查 method 才擋得下來
        for target in ["http://media.test/", "media.test:\(upstream.port)"] {
            let client = try TestSocket(connectingTo: port)
            client.send(Data("GET \(target) HTTP/1.1\r\nHost: media.test\r\n\r\n\(upstream.token)\n".utf8))
            let response = client.readToEnd()

            XCTAssertTrue(response.closed, target)
            XCTAssertEqual(response.data, Data(), target)
        }
        XCTAssertEqual(resolver.hosts, ["www.youtube.com"])
        XCTAssertEqual(upstream.acceptedCount, 0)
    }

    func testE8_UnresolvableOrLiteralAddressGets502() async throws {
        let upstream = try Upstream { _, _ in }
        // 127.0.0.1 真的有上游：只擋「連不上」而沒有擋 IP 的實作會在這裡回 200。
        let cases: [(String, YouTubeDirectConnection.AddressResolver)] = [
            ("media.test:\(upstream.port)", { _ in [] }),
            ("media.test:\(upstream.port)", { _ in await Self.neverResponds() }),
            ("192.0.2.1:443", { _ in ["127.0.0.1"] }),
            ("127.0.0.1:\(upstream.port)", { _ in ["127.0.0.1"] }),
            ("[::1]:\(upstream.port)", { _ in ["127.0.0.1"] })
        ]

        for (target, resolve) in cases {
            let resolver = StubResolver { $0 == "www.youtube.com" ? ["127.0.0.1"] : try await resolve($0) }
            let port = try await proxyPort(of: makeConnection(resolver: resolver))
            let client = try TestSocket(connectingTo: port)
            // token 緊接在 CONNECT 後面送出：錯誤地連到上游時，上游一定認得出這條連線。
            client.send(Data("CONNECT \(target) HTTP/1.1\r\n\r\n\(upstream.token)\n".utf8))
            let response = client.readToEnd()

            XCTAssertTrue(response.closed, target)
            XCTAssertTrue(response.data.starts(with: Data("HTTP/1.1 502 ".utf8)), target)
        }
        XCTAssertEqual(upstream.acceptedCount, 0)
    }

    func testE9_FallsBackToNextAddressAfterTimeout() async throws {
        let upstream = try Upstream { socket, _ in socket.send(Data("ok".utf8)) }
        let resolver = StubResolver { _ in ["127.0.0.2", "127.0.0.1"] }
        let port = try await proxyPort(of: makeConnection(resolver: resolver))

        let start = ContinuousClock.now
        let client = try openTunnel(through: port, to: upstream)

        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(300), "沒有先嘗試第一個位址")
        XCTAssertEqual(client.readToEnd().data, Data("ok".utf8))
    }

    func testOnlyFirstThreeAddressesAreTried() async throws {
        let upstream = try Upstream { _, _ in }
        let resolver = StubResolver { _ in ["127.0.0.2", "127.0.0.3", "127.0.0.4", "127.0.0.1"] }
        let port = try await proxyPort(of: makeConnection(resolver: resolver))

        let client = try TestSocket(connectingTo: port)
        client.send(Data("CONNECT media.test:\(upstream.port) HTTP/1.1\r\n\r\n".utf8))

        XCTAssertTrue(client.readToEnd().data.starts(with: Data("HTTP/1.1 502 ".utf8)))
    }

    func testE10_ClientDisconnectClosesUpstream() async throws {
        let upstreamClosed = expectation(description: "上游看到連線關閉")
        let upstream = try Upstream { socket, _ in
            let chunk = Data(count: 64 * 1024)
            let deadline = Date(timeIntervalSinceNow: 5)
            while Date() < deadline {
                if !socket.send(chunk) { return upstreamClosed.fulfill() }
            }
        }
        let port = try await proxyPort(of: makeConnection())

        let client = try openTunnel(through: port, to: upstream)
        XCTAssertEqual(client.read(count: 1024).count, 1024)
        client.close()

        await fulfillment(of: [upstreamClosed], timeout: 2)
    }

    /// 閒置中（沒有資料在傳）的連線只能靠收到 EOF 得知對方離開，和傳輸中的寫入失敗是不同路徑。
    func testE10_IdleClientDisconnectClosesUpstream() async throws {
        let upstreamClosed = expectation(description: "上游看到連線關閉")
        let upstream = try Upstream { socket, _ in
            if socket.readToEnd().closed { upstreamClosed.fulfill() }
        }
        let port = try await proxyPort(of: makeConnection())

        let client = try openTunnel(through: port, to: upstream)
        client.close()

        await fulfillment(of: [upstreamClosed], timeout: 2)
    }

    func testE10_UpstreamResetClosesClientWithoutExtraBytes() async throws {
        let clientGotData = DispatchSemaphore(value: 0)
        let upstream = try Upstream { socket, _ in
            socket.send(Data("partial".utf8))
            _ = clientGotData.wait(timeout: .now() + 5)
            socket.reset()
        }
        let port = try await proxyPort(of: makeConnection())

        let client = try openTunnel(through: port, to: upstream)
        XCTAssertEqual(client.read(count: 7), Data("partial".utf8))
        clientGotData.signal()
        let start = ContinuousClock.now
        let rest = client.readToEnd()

        XCTAssertTrue(rest.closed)
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(rest.data, Data())
    }

    func testE11_ConcurrentLargeTransfersKeepContentIntact() async throws {
        let payloads = (0..<5).map { _ in Self.randomData(count: 20 * 1024 * 1024) }
        let upstream = try Upstream { socket, index in socket.send(payloads[index]) }
        let port = try await proxyPort(of: makeConnection())

        let digests = try await withThrowingTaskGroup(of: SHA256.Digest.self) { group in
            for _ in payloads {
                let client = try openTunnel(through: port, to: upstream)
                group.addTask {
                    await withCheckedContinuation { continuation in
                        DispatchQueue.global().async {
                            continuation.resume(returning: SHA256.hash(data: client.readToEnd().data))
                        }
                    }
                }
            }
            return try await group.reduce(into: Set()) { $0.insert($1) }
        }

        XCTAssertEqual(digests, Set(payloads.map { SHA256.hash(data: $0) }))
    }

    // MARK: - DoH 回應

    func testDoHResponseParsing() throws {
        func parse(_ json: String) throws -> [String] {
            try YouTubeDirectConnection.addresses(fromDoHResponse: Data(json.utf8))
        }

        XCTAssertEqual(try parse("""
        {"Status":0,"Answer":[
          {"name":"www.youtube.com","type":5,"TTL":300,"data":"youtube-ui.l.google.com."},
          {"name":"youtube-ui.l.google.com","type":1,"TTL":300,"data":"142.250.198.78"},
          {"name":"youtube-ui.l.google.com","type":1,"TTL":300,"data":"142.250.198.110"}]}
        """), ["142.250.198.78", "142.250.198.110"])
        XCTAssertEqual(try parse("""
        {"Status":0,"Answer":[{"name":"a.test","type":5,"TTL":300,"data":"b.test."}]}
        """), [], "只有 CNAME")
        XCTAssertEqual(try parse(#"{"Status":0}"#), [], "沒有 Answer")
        XCTAssertEqual(try parse("""
        {"Status":2,"Answer":[{"name":"a.test","type":1,"TTL":300,"data":"142.250.198.78"}]}
        """), [], "Status 不是 0")
        XCTAssertThrowsError(try parse("<html></html>"))
    }
}

// MARK: - 測試工具

private extension YouTubeDirectConnectionTests {
    func makeConnection(
        isEnabled: @escaping @Sendable () -> Bool = { true },
        resolver: StubResolver = StubResolver { _ in ["127.0.0.1"] },
        failureMemory: Duration = .seconds(60),
        log: Recorder<String> = Recorder(),
        makeListener: @escaping @Sendable () throws -> NWListener = { try YouTubeDirectConnection.loopbackListener() }
    ) -> YouTubeDirectConnection {
        YouTubeDirectConnection(
            isEnabled: isEnabled,
            resolveAddresses: { try await resolver.resolve($0) },
            timing: .init(
                lookup: .milliseconds(300), connect: .milliseconds(300),
                listenerStart: .seconds(1), failureMemory: failureMemory
            ),
            makeListener: makeListener,
            log: { log.append($0) }
        )
    }

    func proxyPort(in environment: [String: String]) -> UInt16? {
        environment["https_proxy"].flatMap(URL.init(string:))?.port.flatMap(UInt16.init(exactly:))
    }

    func proxyPort(of connection: YouTubeDirectConnection) async throws -> UInt16 {
        let environment = await connection.processEnvironment(for: Self.watchURL)
        return try XCTUnwrap(proxyPort(in: environment))
    }

    /// 經 proxy 連到上游並登記 token；回傳的 socket 接下來讀到的都是上游的內容。
    func openTunnel(through port: UInt16, to upstream: Upstream) throws -> TestSocket {
        let client = try TestSocket(connectingTo: port)
        client.send(Data("CONNECT media.test:\(upstream.port) HTTP/1.1\r\nHost: media.test\r\n\r\n".utf8))
        let header = client.readLine() + client.readLine()
        guard header.hasPrefix("HTTP/1.1 200 "), header.hasSuffix("\r\n\r\n") else {
            throw TestSocket.Failure(description: "CONNECT 回應：\(header)")
        }
        client.send(Data("\(upstream.token)\n".utf8))
        return client
    }

    /// 不理會取消也不回應的解析器，等到測試的時間上限之後很久才返回。
    static func neverResponds() async -> [String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { continuation.resume(returning: ["127.0.0.1"]) }
        }
    }

    static func randomData(count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, count) }
        return data
    }
}

/// 可跨執行緒附加與讀取的紀錄。
private final class Recorder<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    var values: [Value] { lock.withLock { storage } }
    func append(_ value: Value) { lock.withLock { storage.append(value) } }
}

private final class StubResolver: Sendable {
    private let recorder = Recorder<String>()
    private let answer: YouTubeDirectConnection.AddressResolver

    init(_ answer: @escaping YouTubeDirectConnection.AddressResolver) { self.answer = answer }

    var hosts: [String] { recorder.values }

    func resolve(_ host: String) async throws -> [String] {
        recorder.append(host)
        return try await answer(host)
    }
}

/// 測試上游。開發工具可能探測新開的 loopback 埠，所以只有第一行帶著 token 的連線才算數。
private final class Upstream: @unchecked Sendable {
    let token = UUID().uuidString
    let port: UInt16
    private let listener: TestSocket
    private let accepted = Recorder<Int>()
    private let lock = NSLock()

    var acceptedCount: Int { accepted.values.count }

    /// `handler` 收到第幾條（從 0 開始）登記過的連線；返回後連線會關閉。
    init(handler: @escaping @Sendable (TestSocket, Int) -> Void) throws {
        listener = try TestSocket.listening()
        port = listener.localPort
        let listener = listener
        Thread.detachNewThread { [weak self] in
            while let socket = listener.accept() {
                Thread.detachNewThread { [weak self] in
                    defer { socket.close() }
                    guard let index = self?.register(firstLine: socket.readLine()) else { return }
                    handler(socket, index)
                }
            }
        }
    }

    deinit { listener.close() }

    private func register(firstLine: String) -> Int? {
        guard firstLine.contains(token) else { return nil }
        return lock.withLock {
            accepted.append(accepted.values.count)
            return accepted.values.count - 1
        }
    }
}

/// 阻塞式 loopback socket。用 BSD socket 是為了能送出 RST，並分辨「對方關閉」與「讀取逾時」。
private final class TestSocket: @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private let descriptor: Int32
    private let lock = NSLock()
    private var isClosed = false

    private init(descriptor: Int32) {
        self.descriptor = descriptor
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { close() }

    convenience init(connectingTo port: UInt16) throws {
        self.init(descriptor: socket(AF_INET, SOCK_STREAM, 0))
        let result = Self.withLoopbackAddress(port: port) { connect(descriptor, $0, $1) }
        guard result == 0 else { throw Failure(description: "connect 失敗：\(errno)") }
    }

    static func listening() throws -> TestSocket {
        let listener = TestSocket(descriptor: socket(AF_INET, SOCK_STREAM, 0))
        var noTimeout = timeval()
        setsockopt(listener.descriptor, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, socklen_t(MemoryLayout<timeval>.size))
        guard withLoopbackAddress(port: 0, { bind(listener.descriptor, $0, $1) }) == 0,
              listen(listener.descriptor, 16) == 0 else {
            throw Failure(description: "listen 失敗：\(errno)")
        }
        return listener
    }

    var localPort: UInt16 {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        return UInt16(bigEndian: address.sin_port)
    }

    func accept() -> TestSocket? {
        let client = Darwin.accept(descriptor, nil, nil)
        return client >= 0 ? TestSocket(descriptor: client) : nil
    }

    @discardableResult
    func send(_ data: Data) -> Bool {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.send(descriptor, buffer.baseAddress! + offset, buffer.count - offset, 0)
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    /// 逐 byte 讀到換行為止，不多讀後面的內容。
    func readLine() -> String {
        var line = Data()
        while line.last != UInt8(ascii: "\n") {
            let byte = read(count: 1)
            guard !byte.isEmpty else { break }
            line += byte
        }
        return String(decoding: line, as: UTF8.self)
    }

    func read(count: Int) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: count)
        while data.count < count {
            let received = recv(descriptor, &buffer, count - data.count, 0)
            guard received > 0 else { break }
            data.append(contentsOf: buffer[..<received])
        }
        return data
    }

    /// `closed` 為 false 代表等到逾時，對方沒有關閉。
    func readToEnd() -> (data: Data, closed: Bool) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let received = recv(descriptor, &buffer, buffer.count, 0)
            if received == 0 { return (data, true) }
            if received < 0 { return (data, errno == ECONNRESET) }
            data.append(contentsOf: buffer[..<received])
        }
    }

    /// 以 RST 結束連線。
    func reset() {
        var option = linger(l_onoff: 1, l_linger: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size))
        close()
    }

    func close() {
        lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            // 只 close 不會喚醒阻塞在 accept 的執行緒
            shutdown(descriptor, SHUT_RDWR)
            Darwin.close(descriptor)
        }
    }

    private static func withLoopbackAddress(port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }
}
