import Foundation
import os

private let cloudLog = Logger(subsystem: "local.elink-ai.bridge", category: "cloud")

struct CloudSession: Codable, Equatable {
    let email: String
    let token: String
    let secret: AccountCrypto.Secret
}

struct CloudDevice: Identifiable, Decodable, Equatable {
    let id: String
    let name: String
    let lastSeenAt: Date

    enum CodingKeys: String, CodingKey {
        case id, name
        case lastSeenAt = "last_seen_at"
    }
}

struct CloudRecord: Codable, Equatable {
    let recordID: String
    let revision: Int64
    let sealed: String
    var stream: String?

    enum CodingKeys: String, CodingKey {
        case recordID = "record_id"
        case revision, sealed, stream
    }
}

extension CloudRecord {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        stream = try values.decodeIfPresent(String.self, forKey: .stream)
        if stream == HistorySync.stream {
            recordID = (try? values.decode(String.self, forKey: .recordID)) ?? ""
            revision = (try? values.decode(Int64.self, forKey: .revision)) ?? 0
            sealed = (try? values.decode(String.self, forKey: .sealed)) ?? ""
        } else {
            recordID = try values.decode(String.self, forKey: .recordID)
            revision = try values.decode(Int64.self, forKey: .revision)
            sealed = try values.decode(String.self, forKey: .sealed)
        }
    }
}

struct CloudPage: Decodable, Equatable {
    let cursor: Int64
    let records: [CloudRecord]
    let hasMore: Bool
    var supportedStreams: [String]?

    enum CodingKeys: String, CodingKey {
        case cursor, records
        case hasMore = "has_more"
        case supportedStreams = "supported_streams"
    }
}

enum CloudAPIError: LocalizedError, Equatable {
    case unauthorized, invalidLogin, invalidEmail, gmailRequired, invalidPassword, invalidCode
    case invalidDevice, deviceLimit, quotaExceeded, rateLimited, invalidCursor, invalidResponse, unavailable

    var errorDescription: String? {
        switch self {
        case .unauthorized: return tr("登录已失效，请重新登录", "Session expired. Sign in again.")
        case .invalidLogin: return tr("邮箱或密码错误", "Incorrect email or password.")
        case .invalidEmail: return tr("请输入有效邮箱", "Enter a valid email address.")
        case .gmailRequired: return tr("请使用 @gmail.com 邮箱注册", "Register with an @gmail.com address.")
        case .invalidPassword: return tr("注册密码至少需要 12 个字符", "Use at least 12 characters for your new password.")
        case .invalidCode: return tr("验证码无效、已过期或邮箱已注册", "Invalid or expired code, or email already registered.")
        case .invalidDevice: return tr("设备信息无效", "Invalid device information.")
        case .deviceLimit: return tr("设备已达上限，请先移除其他设备", "Device limit reached. Remove another device first.")
        case .quotaExceeded: return tr("同步数据超出限制", "Sync data exceeds the limit.")
        case .rateLimited: return tr("请求过于频繁，请稍后重试", "Too many requests. Try again later.")
        case .invalidCursor: return tr("云端同步进度已失效，请重试", "Cloud sync progress is out of date. Try again.")
        case .invalidResponse: return tr("无法验证云端数据", "Unable to verify cloud data.")
        case .unavailable: return tr("暂时无法连接云服务", "Cloud service unavailable. Try again later.")
        }
    }
}

private final class CloudRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct CloudAPI {
    private var baseURL = URL(string: "https://cloud.lovepipi.com")!
    private let session: URLSession

    init(session: URLSession? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpShouldSetCookies = false
        config.urlCache = nil
        self.session = session ?? URLSession(configuration: config)
    }

    #if DEBUG
    init(baseURL: URL, session: URLSession? = nil) {
        self.init(session: session)
        precondition(baseURL.host == "127.0.0.1" || baseURL.host == "localhost")
        self.baseURL = baseURL
    }
    #endif

    func sendCode(email: String) async throws {
        let email = try Self.email(email, registering: true)
        let body = try JSONEncoder().encode(["email": email, "purpose": "register"])
        _ = try await request("codes", body: body, expected: 202)
    }

    func authenticate(email: String, password: String, code: String?,
                      deviceID: String, deviceName: String) async throws -> CloudSession {
        struct Credentials: Encodable {
            let email: String
            let auth_key: String
            let device_id: String
            let device_name: String
            let code: String?
            let kdf_version: Int?
            let wrapped: String?
        }
        struct Reply: Decodable {
            let token: String
            let kdf_version: Int?
            let wrapped: String?
        }

        let email = try Self.email(email, registering: code != nil)
        let code = code?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let code {
            guard password.precomposedStringWithCompatibilityMapping.count >= 12 else {
                throw CloudAPIError.invalidPassword
            }
            guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw CloudAPIError.invalidCode
            }
        } else if password.isEmpty {
            throw CloudAPIError.invalidLogin
        }
        guard Self.validDeviceID(deviceID), (1...64).contains(deviceName.unicodeScalars.count),
              !deviceName.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw CloudAPIError.invalidDevice
        }

        let keys = try AccountCrypto.PasswordKeys(email: email, password: password)
        let generated = code == nil ? nil : AccountCrypto.Secret.generate(timezone: TimeZone.current.identifier)
        let credentials = Credentials(email: email, auth_key: keys.authKey,
                                      device_id: deviceID, device_name: deviceName, code: code,
                                      kdf_version: generated == nil ? nil : AccountCrypto.kdfVersion,
                                      wrapped: try generated.map { try keys.wrap($0) })
        try Task.checkCancellation()
        let result = try await request(code == nil ? "login" : "register", body: JSONEncoder().encode(credentials))
        let reply = try decode(Reply.self, from: result)
        guard !reply.token.isEmpty, reply.token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw CloudAPIError.invalidResponse
        }
        let secret: AccountCrypto.Secret
        if let generated {
            secret = generated
        } else {
            guard reply.kdf_version == AccountCrypto.kdfVersion, let wrapped = reply.wrapped,
                  let opened = try? keys.unwrap(wrapped), TimeZone(identifier: opened.timezone) != nil else {
                throw CloudAPIError.invalidResponse
            }
            secret = opened
        }
        return CloudSession(email: email, token: reply.token, secret: secret)
    }

    func devices(token: String) async throws -> [CloudDevice] {
        struct Reply: Decodable {
            let devices: [CloudDevice]
        }
        let data = try await request("devices", method: "GET", token: token)
        let devices = try decode(Reply.self, from: data).devices
        guard devices.allSatisfy({ Self.validDeviceID($0.id) }), Set(devices.map(\.id)).count == devices.count else {
            throw CloudAPIError.invalidResponse
        }
        return devices
    }

    func removeDevice(id: String, token: String) async throws {
        guard Self.validDeviceID(id) else { throw CloudAPIError.invalidDevice }
        _ = try await request("devices/\(id)", method: "DELETE", token: token, expected: 204)
    }

    struct MissingStreamRoute: Error {}

    func sync(cursor: Int64, records: [CloudRecord], streams: [String]? = nil, token: String) async throws -> CloudPage {
        struct Upload: Encodable {
            let cursor: Int64
            let records: [CloudRecord]
            let streams: [String]?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(Upload(cursor: cursor, records: records, streams: streams))
        // 能力协商后即使切到旧服务端，也不能让它把会话当成普通记录写入。
        let path = records.contains { $0.stream != nil } ? "sync/streams" : "sync"
        let reply = try await request(path, body: data, token: token)
        return try decode(CloudPage.self, from: reply)
    }

    private static func email(_ value: String, registering: Bool) throws -> String {
        guard let email = AccountCrypto.normalizedEmail(value) else { throw CloudAPIError.invalidEmail }
        if registering && !email.hasSuffix("@gmail.com") { throw CloudAPIError.gmailRequired }
        return email
    }

    private static func validDeviceID(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let value = try? decoder.decode(type, from: data) else { throw CloudAPIError.invalidResponse }
        return value
    }

    private func request(_ path: String, method: String = "POST", body: Data? = nil,
                         token: String? = nil, expected: Int = 200) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/\(path)"))
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: CloudRedirectBlocker())
        } catch {
            try Task.checkCancellation()
            let error = error as NSError
            cloudLog.error("\(method, privacy: .public) v1/\(path, privacy: .public) failed: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
            throw CloudAPIError.unavailable
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw CloudAPIError.invalidResponse }
        switch status {
        case expected: return data
        case 400 where path == "sync" || path == "sync/streams":
            guard let body = try? JSONDecoder().decode([String: String].self, from: data),
                  body["error"] == "invalid_request", body["field"] == "cursor" else {
                throw CloudAPIError.invalidResponse
            }
            throw CloudAPIError.invalidCursor
        case 401: throw token == nil ? CloudAPIError.invalidLogin : CloudAPIError.unauthorized
        case 403: throw CloudAPIError.invalidCode
        case 404 where path == "sync/streams": throw MissingStreamRoute()
        case 409: throw CloudAPIError.deviceLimit
        case 413: throw CloudAPIError.quotaExceeded
        case 429: throw CloudAPIError.rateLimited
        case 500...599:
            cloudLog.error("\(method, privacy: .public) v1/\(path, privacy: .public) returned HTTP \(status, privacy: .public)")
            throw CloudAPIError.unavailable
        default: throw CloudAPIError.invalidResponse
        }
    }
}
