import XCTest
@testable import ElinkAIBridge

/// 用假的 ssh 脚本验证参数、口令应答和子进程收尾，不联网，也不读写 ~/.ssh。
final class SSHConnectionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("elink-ssh-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func file(_ name: String) -> String { directory.appendingPathComponent(name).path }

    private func contents(_ name: String) -> String {
        ((try? String(contentsOfFile: file(name), encoding: .utf8)) ?? "").trimmingCharacters(in: .newlines)
    }

    private func passwordServer() -> SSHServer {
        SSHServer(name: "", host: "example.test", user: "u", auth: .password, password: "p a$s'\"%")
    }

    private func keyServer(passphrase: String = "") throws -> SSHServer {
        try Data("key".utf8).write(to: directory.appendingPathComponent("id"))
        return SSHServer(name: "", host: "example.test", user: "u", auth: .key, keyPath: file("id"),
                         passphrase: passphrase)
    }

    /// `body` 里可以用 $T 指代测试目录。
    private func run(_ body: String, on server: SSHServer, script: String = "true", timeout: TimeInterval = 20,
                     operation: CancellableOperation? = nil) throws -> Result<Data, SSHFailure> {
        let ssh = directory.appendingPathComponent("ssh")
        try Data("#!/bin/sh\nT='\(directory.path)'\n\(body)\n".utf8).write(to: ssh)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ssh.path)
        return SSHConnection(ssh: ssh.path, knownHosts: file("known_hosts"))
            .run(script, on: server, timeout: timeout, operation: operation)
    }

    private func assertGone(_ name: String, line: UInt = #line) throws {
        let pid = try XCTUnwrap(pid_t(contents(name)), line: line)
        // 孙进程由 launchd 收割，可能晚一点点。
        for _ in 0..<100 where kill(pid, 0) == 0 { usleep(20_000) }
        XCTAssertEqual(kill(pid, 0), -1, "\(name) 仍在", line: line)
    }

    // MARK: - 参数

    func testArgumentsPerAuthMode() throws {
        var server = passwordServer()
        server.port = 2222
        let password = SSHConnection.arguments(for: server, known: false, knownHosts: nil)
        XCTAssertEqual(Array(password.suffix(7)), ["-p", "2222", "-l", "u", "--", "example.test", "/bin/sh -s"])
        for option in ["/dev/null", "StrictHostKeyChecking=accept-new", "PubkeyAuthentication=no",
                       "PreferredAuthentications=password,keyboard-interactive", "NumberOfPasswordPrompts=1"] {
            XCTAssertTrue(password.contains(option), option)
        }
        XCTAssertFalse(password.contains { $0.contains(server.password) })

        server.auth = .key
        server.keyPath = "/k/100% \"a\\b\""
        server.passphrase = "hunter2"
        let key = SSHConnection.arguments(for: server, known: true, knownHosts: nil)
        for option in ["/dev/null", "StrictHostKeyChecking=yes", "IdentitiesOnly=yes", "IdentityAgent=none",
                       "PreferredAuthentications=publickey", #"IdentityFile="/k/100%% \"a\\b\"""#] {
            XCTAssertTrue(key.contains(option), option)
        }
        XCTAssertFalse(key.contains { $0.contains("hunter2") })

        server.auth = .automatic
        server.port = 22
        let automatic = SSHConnection.arguments(for: server, known: false, knownHosts: nil)
        for option in ["BatchMode=yes", "ControlMaster=no", "RemoteCommand=none", "ClearAllForwardings=yes"] {
            XCTAssertTrue(automatic.contains(option), option)
        }
        XCTAssertFalse(automatic.contains("-p"), "不能盖掉配置里的 Port")
    }

    func testInvalidServerNeverStartsSSH() throws {
        var server = passwordServer()
        server.host = "-oProxyCommand=touch /tmp/x"
        guard case .failure(.invalid) = try run("touch \"$T/started\"", on: server) else { return XCTFail() }
        server = try keyServer()
        server.keyPath = file("missing")
        XCTAssertEqual(try run("touch \"$T/started\"", on: server), .failure(.keyUnreadable))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("started")))
    }

    // MARK: - 口令

    func testPasswordGoesOnlyThroughAskpass() throws {
        let server = passwordServer()
        let result = try run("""
        printf '%s\\n' "$@" > "$T/args"
        echo "$SSH_ASKPASS" > "$T/askpass"
        cat "$SSH_ASKPASS" > "$T/askpass-text"
        stat -f %Lp "$(dirname "$SSH_ASKPASS")" > "$T/mode"
        "$SSH_ASKPASS" "u@example.test's password: " > "$T/answer"
        cat
        """, on: server, script: "echo hi\n")
        XCTAssertEqual(result, .success(Data("echo hi\n".utf8)))
        XCTAssertEqual(contents("answer"), server.password)
        XCTAssertEqual(contents("mode"), "700")
        XCTAssertFalse(contents("args").contains(server.password))
        XCTAssertFalse(contents("askpass-text").contains(server.password))
        XCTAssertFalse(FileManager.default.fileExists(atPath: contents("askpass")), "临时目录要清掉")
    }

    func testAskpassAnswersOnlyExpectedPrompts() throws {
        for prompt in ["u@example.test's password: ", "(u@example.test) Password: ", "(u@example.test) password:",
                       "(u@example.test) Password for u@freebsd:", "(u@example.test) u@example.test's password: "] {
            XCTAssertEqual(try run("\"$SSH_ASKPASS\" \"\(prompt)\"", on: passwordServer()),
                           .success(Data((passwordServer().password + "\n").utf8)), prompt)
        }
        for prompt in ["Are you sure you want to continue connecting (yes/no/[fingerprint])? ",
                       "(u@example.test) Verification code: ", "(u@example.test) New password: ",
                       "Enter u@example.test's new password: ", "u@jump.test's password: ",
                       "(u@jump.test) Password: ", "Enter passphrase for key '/k': "] {
            XCTAssertEqual(try run("\"$SSH_ASKPASS\" \"\(prompt)\" > \"$T/answer\"; touch \"$T/continued\"",
                                   on: passwordServer()), .failure(.authentication), prompt)
            XCTAssertEqual(contents("answer"), "", prompt)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file("continued")), "ssh 应当被结束：\(prompt)")
        }
    }

    func testAskpassAnswersOnce() throws {
        XCTAssertEqual(try run("""
        "$SSH_ASKPASS" "u@example.test's password: " > /dev/null
        "$SSH_ASKPASS" "(u@example.test) Password: " > "$T/second"
        """, on: passwordServer()), .failure(.authentication))
        XCTAssertEqual(contents("second"), "")
    }

    func testPassphrasePrompts() throws {
        let ask = "\"$SSH_ASKPASS\" \"Enter passphrase for key '/k': \""
        XCTAssertEqual(try run(ask, on: keyServer(passphrase: "secret")), .success(Data("secret\n".utf8)))
        XCTAssertEqual(try run(ask, on: keyServer()), .failure(.passphrase), "有口令但没填")
        XCTAssertEqual(try run("\(ask); \(ask)", on: keyServer(passphrase: "wrong")), .failure(.passphrase))
    }

    // MARK: - 主机密钥

    func testSharedConnectionStaysInTheBackgroundForTheTerminal() throws {
        let ssh = directory.appendingPathComponent("ssh")
        func share(_ body: String) throws -> Bool {
            try Data("#!/bin/sh\nT='\(directory.path)'\n\(body)\n".utf8).write(to: ssh)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ssh.path)
            return SSHConnection(ssh: ssh.path, knownHosts: file("known_hosts"))
                .share(passwordServer(), at: file("socket"), timeout: 20)
        }
        XCTAssertFalse(try share("exit 0"), "没有留下连接")
        XCTAssertFalse(try share("touch \"$T/socket\"; exit 255"), "没登录成功")
        XCTAssertTrue(try share("printf '%s\\n' \"$@\" > \"$T/args\"; touch \"$T/socket\""))
        let arguments = contents("args")
        for option in ["ControlMaster=yes", "ControlPath=\"\(file("socket"))\"", "ControlPersist=60", "SendEnv=LANG LC_*",
                       "StrictHostKeyChecking"] {
            XCTAssertTrue(arguments.contains(option), option)
        }
        XCTAssertFalse(arguments.contains(passwordServer().password))
    }

    func testKnownHostRequiresStrictChecking() throws {
        let check = "printf '%s\\n' \"$@\" | grep StrictHostKeyChecking"
        XCTAssertEqual(try run(check, on: passwordServer()), .success(Data("StrictHostKeyChecking=accept-new\n".utf8)))

        let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"
        try "example.test \(key)\n[example.test]:2222 \(key)\n"
            .write(toFile: file("known_hosts"), atomically: true, encoding: .utf8)
        var server = passwordServer()
        server.host = "Example.TEST"
        XCTAssertEqual(try run(check, on: server), .success(Data("StrictHostKeyChecking=yes\n".utf8)))
        server.port = 2222
        XCTAssertEqual(try run(check, on: server), .success(Data("StrictHostKeyChecking=yes\n".utf8)))
        server.port = 2223
        XCTAssertEqual(try run(check, on: server), .success(Data("StrictHostKeyChecking=accept-new\n".utf8)))
    }

    /// 同步来的密码只发给公钥对得上的那台，哪怕本机认识同一地址上的另一台。
    func testSyncedPasswordNeedsAVerifiedHostKey() throws {
        let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"
        var server = passwordServer()
        server.port = 2222
        server.hostKeys = ""
        XCTAssertEqual(try run("touch \"$T/started\"", on: server), .failure(.hostKeyUnverified))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("started")))

        server.hostKeys = key
        let show = """
        for o; do case "$o" in StrictHostKeyChecking=*) echo "$o";; UserKnownHostsFile=*) eval "cat ${o#*=}";; esac; done
        """
        XCTAssertEqual(try run(show, on: server),
                       .success(Data("StrictHostKeyChecking=yes\n[example.test]:2222 \(key)\n".utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("known_hosts")), "不改用户的文件")

        let local = "# note\n[example.test]:2222 \(key) comment\n@cert-authority [example.test]:2222 \(key)\n"
        try local.write(toFile: file("known_hosts"), atomically: true, encoding: .utf8)
        server.hostKeys = ""
        XCTAssertEqual(try run("true", on: server), .failure(.hostKeyUnverified))
        server.hostKeys = "ssh-rsa BBBB"
        XCTAssertEqual(try run(show, on: server),
                       .success(Data("StrictHostKeyChecking=yes\n[example.test]:2222 ssh-rsa BBBB\n".utf8)))
        XCTAssertEqual(try run("printf '%s\n' \"$@\" | grep GlobalKnown", on: server),
                       .success(Data("GlobalKnownHostsFile=/dev/null\n".utf8)))
        XCTAssertEqual(SSHConnection(knownHosts: file("known_hosts")).hostKeys(of: server), key)
    }

    func testRefusesWhenTheHostKeyCannotBeRecorded() throws {
        try "".write(toFile: file("known_hosts"), atomically: true, encoding: .utf8)
        for mode in [0o400, 0o200] {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file("known_hosts"))
            guard case .failure(.invalid) = try run("touch \"$T/started\"", on: passwordServer()) else { return XCTFail() }
            XCTAssertFalse(FileManager.default.fileExists(atPath: file("started")))
        }
    }

    /// 用真的 ssh 展开配置：BatchMode 要传给每一跳，主机密钥只在用户没设过时放宽，其余与平时一样
    func testAutomaticConfigOnlyAddsItsTwoSettings() throws {
        let config = file("config")
        try SSHConnection.automaticConfig.write(toFile: config, atomically: true, encoding: .utf8)
        func settings(_ arguments: [String]) throws -> Set<String> {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = arguments + ["-G", "example.test"]
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return Set(String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init))
        }
        let usual = try settings([])
        XCTAssertFalse(usual.isEmpty)
        let ours = try settings(["-F", config])
        XCTAssertTrue(ours.contains("batchmode yes"))
        XCTAssertEqual(ours.subtracting(usual).subtracting(["batchmode yes", "stricthostkeychecking accept-new"]), [])

        try "Host example.test\nStrictHostKeyChecking yes\n".write(toFile: file("user"), atomically: true, encoding: .utf8)
        try SSHConnection.automaticConfig.replacingOccurrences(of: "~/.ssh/config", with: file("user"))
            .write(toFile: config, atomically: true, encoding: .utf8)
        let strict = try settings(["-F", config])
        XCTAssertTrue(strict.contains("stricthostkeychecking true") || strict.contains("stricthostkeychecking yes"))
        XCTAssertFalse(SSHConnection.arguments(for: SSHServer(name: "", host: "h", user: "u"), known: false, knownHosts: nil)
            .contains { $0.hasPrefix("StrictHostKeyChecking") }, "命令行会盖过配置")
    }

    func testPromptMatchesTheHostAsSSHWritesIt() throws {
        for (typed, written) in [("Example.TEST", "example.test"), ("2001:DB8:0:0::1", "2001:db8::1")] {
            var server = passwordServer()
            server.host = typed
            XCTAssertEqual(try run("\"$SSH_ASKPASS\" \"u@\(written)'s password: \"", on: server),
                           .success(Data((server.password + "\n").utf8)), typed)
        }
    }

    // MARK: - 子进程

    func testLargeOutputOnBothStreams() throws {
        let result = try run("""
        head -c 200000 /dev/zero >&2
        head -c 200000 /dev/zero
        head -c 50000 /dev/zero >&2
        """, on: passwordServer())
        XCTAssertEqual(try result.get().count, 200_000)
        XCTAssertEqual(try run("echo $$ > \"$T/pid\"; cat /dev/zero", on: passwordServer()), .failure(.malformed))
        try assertGone("pid")
    }

    func testTimeoutKillsWholeProcessGroup() throws {
        let started = Date()
        XCTAssertEqual(try run("trap '' TERM; echo $$ > \"$T/pid\"; sleep 60 & echo $! > \"$T/child\"; wait",
                               on: passwordServer(), timeout: 1), .failure(.timedOut))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        try assertGone("pid")
        try assertGone("child")
    }

    func testCancellation() throws {
        let operation = CancellableOperation()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { operation.cancel() }
        let started = Date()
        XCTAssertEqual(try run("echo $$ > \"$T/pid\"; exec sleep 60", on: passwordServer(), timeout: 60,
                               operation: operation), .failure(.timedOut))
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
        try assertGone("pid")
    }

    func testDoesNotWaitForLeftoverChildHoldingPipes() throws {
        let started = Date()
        XCTAssertEqual(try run("sleep 60 & echo $! > \"$T/child\"; echo done", on: passwordServer(), timeout: 60),
                       .success(Data("done\n".utf8)))
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
        try assertGone("child")
    }

    func testNonzeroRemoteExitKeepsOutput() throws {
        XCTAssertEqual(try run("echo partial; exit 3", on: passwordServer()), .success(Data("partial\n".utf8)))
    }

    // MARK: - 失败原因

    func testFailureClassification() {
        let login = "Authenticated to h ([127.0.0.1]:22) using \"password\".\n"
        let denied = "u@h: Permission denied (publickey,password).\n"
        let cases: [(Int32, String, SSHServer.Auth, SSHFailure?)] = [
            (0, login, .password, nil),
            (1, login + "cat: /x: Permission denied\n", .password, nil),
            (255, "Welcome! Permission is monitored.\n" + denied, .password, .authentication),
            (255, denied, .key, .authentication),
            (-1, SSHConnection.askpassRefused + "\n", .password, .authentication),
            (-1, SSHConnection.askpassRefused + "\n", .key, .passphrase),
            (255, "Load key \"/k\": invalid format\n" + denied, .key, .keyUnreadable),
            (255, "Load key \"/k\": invalid format\n" + denied, .automatic, .authentication),
            (255, "Received disconnect from ::1: 2: Too many authentication failures\n", .automatic, .authentication),
            (255, "@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @\nHost key verification failed.\n",
             .password, .hostKeyChanged),
            (255, "No ED25519 host key is known for h and you have requested strict checking.\n"
                + "Host key verification failed.\n", .password, .hostKeyChanged),
            (255, "ssh: Could not resolve hostname h: nodename nor servname provided\n", .password, .unreachable),
            (255, "ssh: connect to host h port 22: Connection refused\n", .password, .unreachable),
            (255, "ssh: connect to host h port 22: Operation timed out\n", .password, .timedOut),
            (255, login + "client_loop: send disconnect: Broken pipe\n", .password, .unreachable),
            (255, login + "sh: Permission denied (x)\n", .password, .malformed),
            (255, login + denied, .automatic, .authentication),
            (255, login + "Received disconnect from h port 22:2: Too many authentication failures\n", .automatic,
             .authentication),
            (255, login + "Host key verification failed.\n", .automatic, .hostKeyChanged),
        ]
        for (status, stderr, auth, expected) in cases {
            XCTAssertEqual(SSHConnection.failure(status: status, stderr: stderr, auth: auth), expected, stderr)
        }
    }
}
