import XCTest
@testable import ElinkAIBridge

final class AccountCryptoTests: XCTestCase {
    private struct Vectors: Decodable {
        struct Record: Decodable {
            let node: String
            let day: String?
            let provider: String?
            let recordId: String
            let revision: Int64
            let plaintext: String
            let sealed: String
        }

        let email: String
        let password: String
        let passwordDecomposed: String
        let authKey: String
        let accountKey: String
        let timezone: String
        let wrapped: String
        let usage: Record
        let live: Record
    }

    private func vectors() throws -> Vectors {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/account-crypto-v1.json")
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }

    func testMatchesTheVectorsSharedWithRust() throws {
        let v = try vectors()
        let keys = try AccountCrypto.PasswordKeys(email: v.email, password: v.password)
        XCTAssertEqual(keys.authKey, v.authKey)
        XCTAssertEqual(try AccountCrypto.PasswordKeys(email: v.email.uppercased(),
                                                      password: v.passwordDecomposed).authKey, v.authKey)
        let secret = try keys.unwrap(v.wrapped)
        XCTAssertEqual(secret, .init(accountKey: v.accountKey, timezone: v.timezone))
        XCTAssertEqual(try keys.unwrap(keys.wrap(secret)), secret)

        let cipher = try AccountCrypto.RecordCipher(secret)
        let usage = AccountCrypto.RecordKind.usage(node: v.usage.node, day: try XCTUnwrap(v.usage.day),
                                                   provider: try XCTUnwrap(v.usage.provider))
        for (kind, record) in [(usage, v.usage), (.live(node: v.live.node), v.live)] {
            let id = cipher.recordID(kind)
            XCTAssertEqual(id, record.recordId)
            XCTAssertEqual(try cipher.open(record.sealed, recordID: id, revision: record.revision),
                           Data(record.plaintext.utf8))
        }
    }

    func testRejectsTheWrongPasswordAndRelabelledRecords() throws {
        let v = try vectors()
        let wrong = try AccountCrypto.PasswordKeys(email: v.email, password: "not the password")
        XCTAssertThrowsError(try wrong.unwrap(v.wrapped))

        let cipher = try AccountCrypto.RecordCipher(.generate(timezone: "UTC"))
        let data = Data("data".utf8)
        let sealed = try cipher.seal(data, recordID: "a", revision: 1)
        XCTAssertEqual(try cipher.open(sealed, recordID: "a", revision: 1), data)
        XCTAssertThrowsError(try cipher.open(sealed, recordID: "b", revision: 1))
        XCTAssertThrowsError(try cipher.open(sealed, recordID: "a", revision: 2))
        XCTAssertThrowsError(try cipher.open("AAAA", recordID: "a", revision: 1))
        XCTAssertNotEqual(try cipher.seal(data, recordID: "a", revision: 1), sealed)
    }

    func testEmailRules() {
        XCTAssertEqual(AccountCrypto.normalizedEmail(" Me@Example.Test\n"), "me@example.test")
        for bad in ["", "me", "@x", "me@", "a@b@c", "a b@c", "é@x"] {
            XCTAssertNil(AccountCrypto.normalizedEmail(bad), bad)
        }
    }
}
