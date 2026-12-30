import XCTest
@testable import ElinkAIBridge

final class SSHTerminalTests: XCTestCase {
    private func server(_ auth: SSHServer.Auth, port: Int = 22) -> SSHServer {
        var server = SSHServer(name: "web", host: "203.0.113.7", user: "demo")
        server.auth = auth
        server.port = port
        server.password = "s3cret-password"
        server.passphrase = "s3cret-passphrase"
        server.keyPath = "/Users/me/my keys/it's 100%"
        return server
    }

    func testAutomaticLoginUsesTheUsersOwnConfiguration() {
        XCTAssertEqual(SSHTerminal.arguments(for: server(.automatic)), ["-l", "demo", "--", "203.0.113.7"])
        XCTAssertEqual(SSHTerminal.arguments(for: server(.automatic, port: 2222)),
                       ["-p", "2222", "-l", "demo", "--", "203.0.113.7"])
    }

    func testScriptNeverContainsSecrets() {
        for auth in SSHServer.Auth.allCases {
            XCTAssertFalse(SSHTerminal.script(for: server(auth), sharing: "/tmp/elink-x").contains("s3cret"))
        }
    }

    /// 让真的 ssh 解析一遍：引号、空格和 % 都要原样到达。
    func testSSHReadsTheOptionsAsIntended() throws {
        func resolved(_ server: SSHServer, sharing socket: String? = nil) throws -> [String] {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", SSHTerminal.script(for: server, sharing: socket)
                .replacingOccurrences(of: "rm -f \"$0\"\n", with: "")
                .replacingOccurrences(of: "/usr/bin/ssh ", with: "/usr/bin/ssh -G ")]
            process.standardOutput = pipe
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return String(decoding: output, as: UTF8.self).split(separator: "\n").map(String.init)
        }
        let key = try resolved(server(.key, port: 2222))
        for line in ["user demo", "hostname 203.0.113.7", "port 2222", "identitiesonly yes", "sendenv LC_*"] {
            XCTAssertTrue(key.contains(line), line)
        }
        XCTAssertEqual(key.filter { $0.hasPrefix("identityfile ") }.map { $0.replacingOccurrences(of: "%%", with: "%") },
                       ["identityfile /Users/me/my keys/it's 100%"])
        // 引号后面跟组合重音
        var accented = server(.key)
        accented.keyPath = "/Users/me/a'\u{301} \"\u{301} b"
        XCTAssertTrue(try resolved(accented).contains { Array($0.utf8) == Array("identityfile \(accented.keyPath)".utf8) })

        let password = try resolved(server(.password), sharing: "/tmp/it's 100% a/elink-x")
        XCTAssertTrue(password.contains("controlpath /tmp/it's 100% a/elink-x"), "\(password)")
        XCTAssertTrue(password.contains("controlmaster false"), "终端只接上，自己不开")
        XCTAssertTrue(password.contains("pubkeyauthentication false") || password.contains("pubkeyauthentication no"))

        var odd = server(.automatic)
        odd.user = "a'; touch /tmp/elink-injected; '"
        XCTAssertTrue(SSHTerminal.script(for: odd).contains(#"'a'\''; touch /tmp/elink-injected; '\'''"#))
    }

    func testScriptRemovesItself() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("elink-\(UUID().uuidString).command")
        try SSHTerminal.script(for: server(.automatic))
            .replacingOccurrences(of: "/usr/bin/ssh", with: "/usr/bin/true").write(to: file, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
