import SQLite3
import XCTest
@testable import ElinkAIBridge

final class SSHServerStoreTests: XCTestCase {
    private var directory: URL!
    private var path: String { directory.appendingPathComponent("usage.db").path }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("elink-ssh-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func server(_ id: String, host: String = "h.test") -> SSHServer {
        SSHServer(id: id, name: id, host: host, user: "u", auth: .password, password: "p")
    }

    private func assertInvalid(_ server: SSHServer, _ message: String = "", line: UInt = #line) {
        XCTAssertThrowsError(try SSHServerStore.validated(server), message, line: line) {
            guard case SSHFailure.invalid(let text) = $0 else { return XCTFail("\($0)", line: line) }
            XCTAssertFalse(text.isEmpty, line: line)
        }
    }

    private func execute(_ sql: String) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
    }

    // MARK: - 存取

    func testSaveKeepsOrderAndSurvivesReopen() throws {
        let store = SSHServerStore(store: UsageStore(path: path))
        XCTAssertEqual(store.load(), [])
        for id in ["a", "b", "c"] { try store.save(server(id)) }
        XCTAssertEqual(try store.save(server("b", host: " new.test ")).host, "new.test")
        try store.remove(id: "a")
        let reopened = SSHServerStore(store: UsageStore(path: path))
        XCTAssertEqual(reopened.load(), [server("b", host: "new.test"), server("c")])
        try reopened.remove(id: "b")
        try reopened.remove(id: "c")
        XCTAssertEqual(reopened.load(), [])
        XCTAssertEqual(reopened.store.sshServersData(), Data())
    }

    func testTableIsAddedToExistingDatabase() throws {
        _ = UsageStore(path: path)
        execute("DROP TABLE ssh_servers")
        let store = SSHServerStore(store: UsageStore(path: path))
        try store.save(server("a"))
        XCTAssertEqual(store.load(), [server("a")])
    }

    func testServerLimit() throws {
        let store = SSHServerStore(store: UsageStore(path: path))
        for index in 0..<SSHServerStore.maxServers { try store.save(server("\(index)")) }
        XCTAssertThrowsError(try store.save(server("extra")))
        XCTAssertNoThrow(try store.save(server("0", host: "changed.test")), "已有的仍可修改")
        XCTAssertEqual(store.load().count, SSHServerStore.maxServers)
    }

    func testCorruptPayloadIsNotOverwritten() throws {
        let usage = UsageStore(path: path)
        let store = SSHServerStore(store: usage)
        let corrupt = Data("not json".utf8)
        XCTAssertTrue(usage.saveSSHServersData(corrupt))
        XCTAssertEqual(store.load(), [])
        XCTAssertThrowsError(try store.save(server("a")))
        XCTAssertThrowsError(try store.remove(id: "a"))
        XCTAssertEqual(usage.sshServersData(), corrupt)
    }

    func testFailedReadOrWriteThrows() throws {
        let store = SSHServerStore(store: UsageStore(path: path))
        try store.save(server("a"))
        execute("CREATE TRIGGER deny BEFORE UPDATE ON ssh_servers BEGIN SELECT RAISE(ABORT, 'no'); END")
        XCTAssertThrowsError(try store.save(server("b")))
        XCTAssertEqual(store.load(), [server("a")])
        execute("DROP TABLE ssh_servers")
        XCTAssertThrowsError(try store.save(server("b")))
    }

    // MARK: - 校验

    func testValidatedTrimsAndFillsName() throws {
        let value = try SSHServerStore.validated(
            SSHServer(name: " ", host: " [::1] ", user: " root\n", auth: .password, password: " p "))
        XCTAssertEqual(value.name, "::1")
        XCTAssertEqual(value.host, "::1")
        XCTAssertEqual(value.user, "root")
        XCTAssertEqual(value.password, " p ", "密码里的空格不能动")
    }

    func testHosts() {
        for host in ["example.com", "my_box", "10.0.0.1", "2001:db8::1", "[2001:db8::1]"] {
            XCTAssertNoThrow(try SSHServerStore.validated(server("a", host: host)), host)
        }
        for host in ["", " ", "-oProxyCommand=x", "[-x]", "a b", "a\nb", "a%h", "%h", "a;b", "$(x)", "u@h",
                     "h:22", "[::1]:22", "ssh://h", "256.1.1.1", "1234", "::zz", "fe80::1%en0", "主机"] {
            assertInvalid(server("a", host: host), host)
        }
    }

    func testPortUserAndPassword() {
        for port in [0, -1, 65536] {
            var value = server("a")
            value.port = port
            assertInvalid(value)
        }
        for user in ["", "-l", "a b", "a\nb", "a;b", "$(x)", "`x`", "%r", "a\\"] {
            var value = server("a")
            value.user = user
            assertInvalid(value, user)
        }
        for user in ["root", "first.last@corp.test", "CORP\\me"] {
            var value = server("a")
            value.user = user
            XCTAssertNoThrow(try SSHServerStore.validated(value), user)
        }
        for password in ["", "a\nb", String(repeating: "x", count: 1024)] {
            var value = server("a")
            value.password = password
            assertInvalid(value)
        }
    }

    func testKeyPathAndUnusedSecrets() throws {
        let key = directory.appendingPathComponent("id key")
        try Data("k".utf8).write(to: key)
        var value = server("a")
        value.keyPath = " \(key.path) "
        value.passphrase = "s"

        let password = try SSHServerStore.validated(value)
        XCTAssertEqual([password.password, password.keyPath, password.passphrase], ["p", "", ""])
        value.auth = .key
        let withKey = try SSHServerStore.validated(value)
        XCTAssertEqual([withKey.password, withKey.keyPath, withKey.passphrase], ["", key.path, "s"])
        value.auth = .automatic
        let automatic = try SSHServerStore.validated(value)
        XCTAssertEqual([automatic.password, automatic.keyPath, automatic.passphrase], ["", "", ""])

        value.auth = .key
        for path in ["", directory.path, directory.path + "/missing", "relative"] {
            value.keyPath = path
            assertInvalid(value, path)
        }
        // 只看展开与否，不依赖用户目录里有什么文件。
        XCTAssertFalse(SSHServerStore.isReadableFile("~/elink-no-such-file-\(UUID().uuidString)"))
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let up = String(repeating: "/..", count: home.split(separator: "/").count)
        value.keyPath = "~\(up)\(key.path)"
        XCTAssertEqual(try SSHServerStore.validated(value).keyPath.hasPrefix("/"), true)
    }
}
