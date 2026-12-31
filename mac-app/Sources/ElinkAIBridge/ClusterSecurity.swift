import CryptoKit
import Foundation
import Security

enum ClusterCryptoError: LocalizedError {
    case invalidCredentials

    var errorDescription: String? {
        switch self {
        case .invalidCredentials: return tr("集群凭据无效", "Invalid cluster credentials")
        }
    }
}

enum ClusterCrypto {
    static let encoder: JSONEncoder = {
        let value = JSONEncoder()
        value.dateEncodingStrategy = .secondsSince1970
        value.outputFormatting = [.sortedKeys]
        return value
    }()

    static let decoder: JSONDecoder = {
        let value = JSONDecoder()
        value.dateDecodingStrategy = .secondsSince1970
        return value
    }()

    static func randomData(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return Data(UUID().uuidString.utf8).prefix(count)
        }
        return Data(bytes)
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func clusterKey(_ credentials: ClusterCredentials) throws -> SymmetricKey {
        guard let encoded = credentials.clusterSecret,
              let data = Data(base64Encoded: encoded), data.count >= 32 else {
            throw ClusterCryptoError.invalidCredentials
        }
        return SymmetricKey(data: data)
    }

    static func derivedKey(_ key: SymmetricKey, purpose: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: key,
            salt: Data("elink-ai-cluster-v2".utf8),
            info: Data(purpose.utf8),
            outputByteCount: 32
        )
    }

    private static let localQuotaKey = SymmetricKey(size: .bits256)

    static func protectedQuotaID(_ identity: String, clusterKey: SymmetricKey? = nil) -> String {
        let key = derivedKey(clusterKey ?? localQuotaKey, purpose: "quota-account-identity")
        let mac = HMAC<SHA256>.authenticationCode(for: Data(identity.utf8), using: key)
        return "auto-" + mac.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

final class ClusterCredentialStore {
    private let store: UsageStore
    private let legacyFallbackURL: URL

    static var defaultLegacyFallbackURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ElinkAI", isDirectory: true)
            .appendingPathComponent("cluster-credentials-v2.json")
    }

    init(store: UsageStore,
         legacyFallbackURL: URL = ClusterCredentialStore.defaultLegacyFallbackURL) {
        self.store = store
        self.legacyFallbackURL = legacyFallbackURL
    }

    func loadOrCreate() -> ClusterCredentials {
        if let data = store.clusterCredentialsData() {
            if let value = try? ClusterCrypto.decoder.decode(ClusterCredentials.self, from: data) {
                return value
            }
            Log.warning("Unreadable sync credentials. Keeping the original database entry.", category: "cluster")
            return ClusterCredentials(nodeID: UUID().uuidString.lowercased(), nodeName: "Mac")
        }

        // Migrate only the file fallback used by pre-SQLite builds. Deliberately
        // never query the old Keychain item, because even reading it can display
        // an authorization prompt for ad-hoc signed builds.
        if let data = try? Data(contentsOf: legacyFallbackURL),
           let value = try? ClusterCrypto.decoder.decode(ClusterCredentials.self, from: data) {
            if store.saveClusterCredentialsData(data) {
                try? FileManager.default.removeItem(at: legacyFallbackURL)
                Log.info("migrated cluster credentials into usage.db", category: "cluster")
            }
            return value
        }

        let name = Host.current().localizedName ?? "Host"
        let value = ClusterCredentials(
            nodeID: UUID().uuidString.lowercased(),
            nodeName: name,
            clusterID: nil,
            clusterSecret: nil,
            timezone: nil
        )
        do { try save(value) }
        catch { Log.warning("cluster credentials could not be persisted: \(error.localizedDescription)", category: "cluster") }
        return value
    }

    func save(_ value: ClusterCredentials) throws {
        let data = try ClusterCrypto.encoder.encode(value)
        guard store.saveClusterCredentialsData(data) else {
            throw BridgeError.message(tr("无法将集群凭据写入 usage.db", "Cannot write cluster credentials to usage.db"))
        }
        try? FileManager.default.removeItem(at: legacyFallbackURL)
    }
}
