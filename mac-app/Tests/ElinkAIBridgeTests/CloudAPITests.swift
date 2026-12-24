import OSLog
import XCTest
@testable import ElinkAIBridge

final class CloudAPIStub: URLProtocol {
    typealias Handler = (URLRequest) throws -> (Int, String)
    static var handler: Handler?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let handler = try XCTUnwrap(Self.handler)
            let (status, data) = try handler(request)
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status,
                                                         httpVersion: nil, headerFields: nil))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(data.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    static func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: rawBody(request)) as? [String: Any])
    }

    static func rawBody(_ request: URLRequest) throws -> Data {
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        if let data = request.httpBody { return data }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

final class CloudAPITests: XCTestCase {
    private func api(handler: @escaping CloudAPIStub.Handler) -> CloudAPI {
        CloudAPIStub.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudAPIStub.self]
        return CloudAPI(session: URLSession(configuration: configuration))
    }

    override func tearDown() {
        CloudAPIStub.handler = nil
        super.tearDown()
    }

    private func expect(_ error: CloudAPIError, _ perform: () async throws -> Void) async {
        do {
            try await perform()
            XCTFail("Expected \(error)")
        } catch let caught {
            XCTAssertEqual(caught as? CloudAPIError, error)
        }
    }

    func testRegisterAndSignInOnAnotherDeviceRecoverTheSameSecret() async throws {
        let address = " Local+Test@GMAIL.COM "
        let password = "fixture password"
        var wrapped = ""
        var authKey = ""
        let api = api { request in
            XCTAssertEqual(request.url?.scheme, "https")
            XCTAssertEqual(request.url?.host, "cloud.lovepipi.com")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let body = try CloudAPIStub.body(request)
            XCTAssertEqual(body["email"] as? String, "local+test@gmail.com")
            switch request.url?.path {
            case "/v1/codes":
                XCTAssertEqual(body["purpose"] as? String, "register")
                return (202, "")
            case "/v1/register":
                XCTAssertEqual(Set(body.keys), ["email", "code", "device_id", "device_name", "auth_key", "kdf_version", "wrapped"])
                XCTAssertEqual(body["kdf_version"] as? Int, 1)
                XCTAssertEqual(body["device_id"] as? String, "a")
                XCTAssertEqual(body["code"] as? String, "012345")
                authKey = try XCTUnwrap(body["auth_key"] as? String)
                XCTAssertEqual(Data(base64Encoded: authKey)?.count, 32)
                wrapped = try XCTUnwrap(body["wrapped"] as? String)
                return (200, #"{"token":"first"}"#)
            case "/v1/login":
                XCTAssertEqual(Set(body.keys), ["email", "device_id", "device_name", "auth_key"])
                XCTAssertEqual(body["auth_key"] as? String, authKey)
                XCTAssertEqual(body["device_id"] as? String, "b")
                return (200, #"{"token":"second","wrapped":"\#(wrapped)","kdf_version":1}"#)
            default:
                XCTFail("Unexpected endpoint")
                return (400, "")
            }
        }
        try await api.sendCode(email: address)
        let first = try await api.authenticate(email: address, password: password, code: "012345",
                                               deviceID: "a", deviceName: "Mac A")
        let second = try await api.authenticate(email: first.email, password: password, code: nil,
                                                deviceID: "b", deviceName: "Mac B")
        XCTAssertEqual(first.email, "local+test@gmail.com")
        XCTAssertEqual(first.token, "first")
        XCTAssertEqual(second.token, "second")
        XCTAssertEqual(first.secret, second.secret)
        XCTAssertNotEqual(wrapped, first.secret.accountKey)
        XCTAssertNotEqual(authKey, first.secret.accountKey)
    }

    func testLocalValidationRejectsInvalidRegistrationAndDevicePaths() async {
        let api = api { _ in
            XCTFail("Invalid input should stay local")
            return (400, "")
        }
        await expect(.gmailRequired) { try await api.sendCode(email: "user@example.test") }
        await expect(.invalidEmail) { try await api.sendCode(email: "wrong@@gmail.com") }
        await expect(.invalidDevice) { try await api.removeDevice(id: "../account", token: "fixture") }
        await expect(.invalidPassword) {
            _ = try await api.authenticate(email: "a@gmail.com", password: "too short", code: "000000",
                                           deviceID: "a", deviceName: "Mac")
        }
        await expect(.invalidCode) {
            _ = try await api.authenticate(email: "a@gmail.com", password: "long enough!", code: "12345x",
                                           deviceID: "a", deviceName: "Mac")
        }
    }

    func testExistingNonGmailAccountCanAttemptLoginButCannotUseCorruptKeys() async {
        let api = api { request in
            XCTAssertEqual(request.url?.path, "/v1/login")
            return (200, #"{"token":"fixture","kdf_version":1,"wrapped":"corrupt"}"#)
        }
        await expect(.invalidResponse) {
            _ = try await api.authenticate(email: "user@example.test", password: "existing", code: nil,
                                           deviceID: "a", deviceName: "Mac")
        }
    }

    func testAuthenticatedSyncAndDeviceOperationsUseServerWireFormat() async throws {
        let id = String(repeating: "a", count: 64)
        let record = CloudRecord(recordID: id, revision: 7, sealed: Data(repeating: 255, count: 36).base64EncodedString())
        let api = api { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            switch request.url?.path {
            case "/v1/devices":
                XCTAssertEqual(request.httpMethod, "GET")
                return (200, #"{"current":"node-2","devices":[{"id":"node-2","name":"Mac","created_at":42,"last_seen_at":99}]}"#)
            case "/v1/devices/node-2":
                XCTAssertEqual(request.httpMethod, "DELETE")
                return (204, "")
            case "/v1/sync":
                let body = try CloudAPIStub.body(request)
                XCTAssertEqual(body["cursor"] as? Int, 11)
                let item = try XCTUnwrap((body["records"] as? [[String: Any]])?.first)
                XCTAssertEqual(item["record_id"] as? String, id)
                XCTAssertEqual(item["revision"] as? Int, 7)
                XCTAssertEqual(item["sealed"] as? String, record.sealed)
                return (200, #"{"cursor":17,"records":[{"record_id":"\#(id)","revision":7,"sealed":"\#(record.sealed)"}],"has_more":true}"#)
            default:
                XCTFail("Unexpected endpoint")
                return (404, "")
            }
        }
        let devices = try await api.devices(token: "fixture")
        XCTAssertEqual(devices, [.init(id: "node-2", name: "Mac", lastSeenAt: Date(timeIntervalSince1970: 99))])
        let page = try await api.sync(cursor: 11, records: [record], token: "fixture")
        XCTAssertEqual(page, CloudPage(cursor: 17, records: [record], hasMore: true))
        try await api.removeDevice(id: "node-2", token: "fixture")
    }

    func testOnlySyncCursorRejectionCanInvalidateProgress() async {
        let invalid = #"{"error":"invalid_request","field":"cursor"}"#
        for (status, body, expected) in [
            (400, invalid, CloudAPIError.invalidCursor),
            (400, #"{"error":"invalid_request","field":"records"}"#, .invalidResponse),
            (400, #"{"error":"other","field":"cursor"}"#, .invalidResponse),
            (400, "cursor", .invalidResponse),
            (422, invalid, .invalidResponse)
        ] {
            let api = api { _ in (status, body) }
            await expect(expected) { _ = try await api.sync(cursor: 8, records: [], token: "fixture") }
        }
        let api = api { _ in (400, invalid) }
        await expect(.invalidResponse) { _ = try await api.devices(token: "fixture") }
    }

    func testRevokedSessionIsDistinctFromServiceAndLoginFailures() async {
        let api = api { request in
            switch request.url?.path {
            case "/v1/devices", "/v1/login": return (401, "private detail")
            case "/v1/codes": return (429, "")
            default: throw URLError(.notConnectedToInternet)
            }
        }
        await expect(.unauthorized) { _ = try await api.devices(token: "fixture") }
        await expect(.invalidLogin) {
            _ = try await api.authenticate(email: "user@example.test", password: "mismatch", code: nil,
                                           deviceID: "a", deviceName: "Mac")
        }
        await expect(.rateLimited) { try await api.sendCode(email: "fixture@gmail.com") }
        await expect(.unavailable) { _ = try await api.sync(cursor: 0, records: [], token: "fixture") }
    }

    func testUnavailableLogsCauseWithoutErrorText() async throws {
        let start = Date()
        let api = api { request in
            if request.url?.path == "/v1/devices/log-503" { return (503, "") }
            throw URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "Bearer secret-marker"])
        }
        await expect(.unavailable) { try await api.removeDevice(id: "log-timeout", token: "fixture") }
        await expect(.unavailable) { try await api.removeDevice(id: "log-503", token: "fixture") }

        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let entries = try store.getEntries(
            at: store.position(date: start),
            matching: NSPredicate(format: "subsystem == 'local.elink-ai.bridge' AND category == 'cloud'"))
        // OSLogStore 偶尔把同一条记录返回两次，时间戳完全相同；真的写了两次时间戳会不同
        var seen = Set<String>()
        let messages = entries.filter { seen.insert("\($0.date.timeIntervalSince1970) \($0.composedMessage)").inserted }
            .map(\.composedMessage)
        XCTAssertEqual(messages.filter { $0.contains("v1/devices/log-") }, [
            "DELETE v1/devices/log-timeout failed: NSURLErrorDomain -1001",
            "DELETE v1/devices/log-503 returned HTTP 503"
        ])
    }
}
