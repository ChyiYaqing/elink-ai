import XCTest
@testable import ElinkAIBridge

final class WebsiteGuardTests: XCTestCase {
    func testLocalNamesPassAndWebsitesDoNot() {
        func blocked(_ host: String?, origin: String? = nil) -> Bool {
            var headers: [String: String] = [:]
            headers["host"] = host
            headers["origin"] = origin
            return WebsiteGuard.isFromWebsite(headers)
        }
        for host in ["127.0.0.1:8765", "192.0.2.5", "[::1]:8765", "localhost:8765", "mac:8765",
                     "Studio.local.:8765", "pi.lan"] {
            XCTAssertFalse(blocked(host), host)
        }
        XCTAssertFalse(blocked(nil))
        for host in ["evil.example", "evil.example.:8765", "127.0.0.1.evil.example", "local.evil.example", "", ":8765", "mac:80.evil.example",
                     "mac/evil.example", "[evil.example]", "[::1", "evil.example.."] {
            XCTAssertTrue(blocked(host), host)
        }
        for origin in ["https://evil.example", "null", "", "http://127.0.0.1:8765"] {
            XCTAssertTrue(blocked("127.0.0.1:8765", origin: origin), origin)
        }
    }

    func testRequestIsJudgedFromItsHeaders() {
        func parse(_ headers: String) -> HTTPServer.ParseOutcome {
            HTTPServer.parseRequest(from: Data("POST /v1/event HTTP/1.1\r\n\(headers)\r\n\r\n".utf8))
        }
        XCTAssertEqual(parse("Host: mac\r\nHost: evil.example"), .invalid)
        XCTAssertEqual(parse("Host: mac\r\nContent-Length: 9"), .incomplete)
        XCTAssertEqual(parse("Host: mac\r\nOrigin:\r\nContent-Length: 9"),
                       .complete(method: "POST", path: "/v1/event", query: [:],
                                 headers: ["host": "mac", "origin": "", "content-length": "9"], body: Data()),
                       "网页请求不等请求体，直接交给服务器拒绝")
    }

    func testServerRejectsWebsitesBeforeTheRoute() async throws {
        // 由系统分配空闲端口，随机挑的可能正被别的连接占用
        let server = HTTPServer(port: 0, routes: [HTTPRouteKey("POST", "/v1/event"): { _ in .json(Data("{}".utf8)) }])
        try server.start()
        var port: UInt16 = 0
        for _ in 0..<200 where port == 0 {
            port = server.listener?.port?.rawValue ?? 0
            if port == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        guard port != 0 else { return XCTFail("服务没有开始监听") }
        func status(_ headers: [String: String]) async throws -> Int? {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/event")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{}".utf8)
            headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
            return (try await URLSession.shared.data(for: request).1 as? HTTPURLResponse)?.statusCode
        }
        var allowed: Int?
        for _ in 0..<50 where allowed == nil {
            allowed = try? await status([:])
            if allowed == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        XCTAssertEqual(allowed, 200)
        let blocked = try await status(["Origin": "https://evil.example"])
        XCTAssertEqual(blocked, 403)
    }
}
