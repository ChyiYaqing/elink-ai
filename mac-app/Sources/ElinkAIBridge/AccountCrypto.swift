import CommonCrypto
import CryptoKit
import Foundation

/// Keys and encryption for the cloud account.
///
/// `elink-tui/src/account_crypto.rs` must produce the same bytes.
/// `fixtures/account-crypto-v1.json` holds both to one set of vectors.
enum AccountCrypto {
    static let kdfVersion = 1
    private static let iterations: UInt32 = 600_000
    private static let salt = Data("elink-ai-account-v1".utf8)
    private static let wrapAAD = Data("wrapped-key-v1".utf8)

    enum Failure: Error {
        case invalidEmail, keyDerivation, invalidAccountKey, invalidData
    }

    /// The email is part of the key salt, so every client must normalize it alike.
    static func normalizedEmail(_ value: String) -> String? {
        let email = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard (3...254).contains(email.utf8.count), email.utf8.allSatisfy({ (33...126).contains($0) }),
              parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        return email.lowercased()
    }

    /// What every machine on the account shares. Never sent in the clear.
    struct Secret: Codable, Equatable {
        /// Base64 of 32 random bytes.
        let accountKey: String
        /// All machines bucket days in this zone, so their totals add up.
        let timezone: String

        static func generate(timezone: String) -> Secret {
            let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            return Secret(accountKey: key.base64EncodedString(), timezone: timezone)
        }

        fileprivate func key() throws -> SymmetricKey {
            guard let data = Data(base64Encoded: accountKey), data.count == 32 else {
                throw Failure.invalidAccountKey
            }
            return SymmetricKey(data: data)
        }
    }

    struct PasswordKeys {
        private let auth: SymmetricKey
        private let wrapping: SymmetricKey

        /// Deliberately slow; call it off the main thread.
        init(email: String, password: String) throws {
            guard let email = AccountCrypto.normalizedEmail(email) else { throw Failure.invalidEmail }
            let salt = Data(SHA256.hash(data: AccountCrypto.salt + Data([0]) + Data(email.utf8)))
            // Keyboards differ in how they compose accents, so hash one form.
            let password = Array(password.precomposedStringWithCompatibilityMapping.utf8)
                .map { CChar(bitPattern: $0) }
            var master = [UInt8](repeating: 0, count: 32)
            let status = salt.withUnsafeBytes { salt in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.count,
                                     salt.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), AccountCrypto.iterations,
                                     &master, master.count)
            }
            guard status == kCCSuccess else { throw Failure.keyDerivation }
            let key = SymmetricKey(data: master)
            auth = AccountCrypto.subkey(key, "auth")
            wrapping = AccountCrypto.subkey(key, "wrap")
        }

        /// Sent to the server to prove the password.
        var authKey: String { auth.withUnsafeBytes { Data($0).base64EncodedString() } }

        func wrap(_ secret: Secret) throws -> String {
            try AccountCrypto.seal(JSONEncoder().encode(secret), key: wrapping, aad: AccountCrypto.wrapAAD)
        }

        func unwrap(_ wrapped: String) throws -> Secret {
            let data = try AccountCrypto.open(wrapped, key: wrapping, aad: AccountCrypto.wrapAAD)
            let secret = try JSONDecoder().decode(Secret.self, from: data)
            _ = try secret.key()
            return secret
        }
    }

    /// What a record describes. Only its keyed hash leaves this machine.
    enum RecordKind {
        case usage(node: String, day: String, provider: String)
        case live(node: String)
        case session(node: String, slot: Int)
        case history(node: String, provider: String, session: String, chunk: Int)
        case server(id: String)

        fileprivate var name: String {
            switch self {
            case let .usage(node, day, provider): return ["usage", node, day, provider].joined(separator: "\0")
            case let .session(node, slot): return ["session", node, String(slot)].joined(separator: "\0")
            case let .history(node, provider, session, chunk):
                return ["history", node, provider, session, String(chunk)].joined(separator: "\0")
            case let .server(id): return ["server", id].joined(separator: "\0")
            case let .live(node): return ["live", node].joined(separator: "\0")
            }
        }
    }

    struct RecordCipher {
        private let idKey: SymmetricKey
        private let dataKey: SymmetricKey

        init(_ secret: Secret) throws {
            let key = try secret.key()
            idKey = AccountCrypto.subkey(key, "record-id")
            dataKey = AccountCrypto.subkey(key, "record")
        }

        func recordID(_ kind: RecordKind) -> String {
            HMAC<SHA256>.authenticationCode(for: Data(kind.name.utf8), using: idKey)
                .map { String(format: "%02x", $0) }.joined()
        }

        /// Binds the ID and revision, so the server cannot swap or relabel records.
        func seal(_ plaintext: Data, recordID: String, revision: Int64) throws -> String {
            try AccountCrypto.seal(plaintext, key: dataKey, aad: Self.aad(recordID, revision))
        }

        func open(_ sealed: String, recordID: String, revision: Int64) throws -> Data {
            try AccountCrypto.open(sealed, key: dataKey, aad: Self.aad(recordID, revision))
        }

        private static func aad(_ recordID: String, _ revision: Int64) -> Data {
            Data("record-v1\0\(recordID)\0\(revision)".utf8)
        }
    }

    private static func subkey(_ key: SymmetricKey, _ purpose: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: Data(purpose.utf8), outputByteCount: 32)
    }

    /// Base64 of nonce, ciphertext and tag.
    private static func seal(_ plaintext: Data, key: SymmetricKey, aad: Data) throws -> String {
        guard let combined = try AES.GCM.seal(plaintext, using: key, authenticating: aad).combined else {
            throw Failure.invalidData
        }
        return combined.base64EncodedString()
    }

    private static func open(_ sealed: String, key: SymmetricKey, aad: Data) throws -> Data {
        guard let combined = Data(base64Encoded: sealed) else { throw Failure.invalidData }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: combined), using: key, authenticating: aad)
    }
}
