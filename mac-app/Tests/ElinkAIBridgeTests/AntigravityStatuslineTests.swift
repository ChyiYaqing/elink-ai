import XCTest
@testable import ElinkAIBridge

final class AntigravityStatuslineTests: XCTestCase {
    private var root: URL!
    private var line: AntigravityStatusline!
    private var settings: URL { line.directory.appendingPathComponent("settings.json") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("elink-agy-\(UUID().uuidString)")
        let hooks = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("hooks")
        line = AntigravityStatusline(directory: root.appendingPathComponent("cli"), bundledHooks: hooks)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func write(_ object: [String: Any]) throws {
        try FileManager.default.createDirectory(at: line.directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: settings)
    }

    private func read() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
    }

    private func command() throws -> String {
        try XCTUnwrap((try read()["statusLine"] as? [String: Any])?["command"] as? String)
    }

    private func run(_ command: String, input: String) throws -> String {
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ProcessInfo.processInfo.environment
            .merging(["ELINK_STATUSLINE_DIR": root.appendingPathComponent("cache").path]) { $1 }
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: output, as: UTF8.self)
    }

    func testInstallKeepsTheExistingLineAndOtherSettingsWhileCapturingTheAccount() throws {
        XCTAssertEqual(line.check(), .notInstalled)
        let original = "printf 'it'\\''s '; cat"
        try write(["model": "x", "statusLine": ["type": "command", "command": original, "stack_with_default": false]])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path)
        let before = try Data(contentsOf: settings)
        XCTAssertEqual(line.check(), .needsSetup)

        try line.install()
        XCTAssertEqual(line.check(), .configured)
        XCTAssertEqual(try read()["model"] as? String, "x")
        XCTAssertEqual((try read()["statusLine"] as? [String: Any])?["stack_with_default"] as? Bool, false)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: settings.path + ".elink-ai.bak")), before)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: settings.path)[.posixPermissions] as? Int, 0o600)

        let input = #"{"email":"me@example.test","quota":{"gemini-5h":{"remaining_fraction":0.5}}}"#
        XCTAssertEqual(try run(command(), input: input), "it's " + input)
        let cached = try String(contentsOf: root.appendingPathComponent("cache/antigravity.json"), encoding: .utf8)
        XCTAssertTrue(cached.contains("me@example.test"))

        let installed = try command()
        try line.install()
        XCTAssertEqual(try command(), installed, "Never wrap twice")
    }

    func testInstallWithoutAnExistingLineKeepsTheDefaultAndPrintsNothing() throws {
        try FileManager.default.createDirectory(at: line.directory, withIntermediateDirectories: true)
        try line.install()
        XCTAssertEqual(line.check(), .configured)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: settings.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual((try read()["statusLine"] as? [String: Any])?["stack_with_default"] as? Bool, true)
        XCTAssertEqual(try run(command(), input: #"{"model":{"display_name":"Gemini"}}"#), "")
    }

    func testCheckFollowsTheScriptAndRequiresTheHookToExist() throws {
        let script = line.directory.appendingPathComponent("mine.sh")
        try write(["statusLine": ["command": script.path]])
        try "#!/bin/sh\n# antigravity-statusline.sh\ncat\n".write(to: script, atomically: true, encoding: .utf8)
        XCTAssertEqual(line.check(), .needsSetup, "A comment is not a call")
        try "cat | \"$(dirname \"$0\")/antigravity-statusline.sh\"\n".write(to: script, atomically: true, encoding: .utf8)
        XCTAssertEqual(line.check(), .needsSetup, "The hook file is missing")
        try line.install()
        XCTAssertEqual(line.check(), .configured)
        XCTAssertEqual(try command(), script.path, "Restoring the files was enough")
    }

    func testUnsafeSettingsAreLeftUntouched() throws {
        try write([:])
        let commented = "{ // mine\n}"
        try commented.write(to: settings, atomically: true, encoding: .utf8)
        XCTAssertEqual(line.check(), .unreadable)
        XCTAssertThrowsError(try line.install())
        XCTAssertEqual(try String(contentsOf: settings, encoding: .utf8), commented)

        try write(["statusLine": ["command": "mine", "enabled": false]])
        XCTAssertEqual(line.check(), .disabled)
        XCTAssertThrowsError(try line.install()) {
            XCTAssertEqual($0 as? AntigravityStatusline.SetupError, .disabled)
        }
        XCTAssertEqual(try command(), "mine")

        line.pythonPaths = []
        try write(["statusLine": ["command": "mine"]])
        XCTAssertEqual(line.check(), .missingPython)
        XCTAssertThrowsError(try line.install())
        XCTAssertEqual(try command(), "mine")
    }

    func testNonObjectStatusLineIsNeverReplaced() throws {
        for value: Any in [false, "mine", [1], NSNull()] {
            try write(["statusLine": value])
            let original = try Data(contentsOf: settings)
            XCTAssertEqual(line.check(), .unreadable)
            XCTAssertThrowsError(try line.install()) {
                XCTAssertEqual($0 as? AntigravityStatusline.SetupError, .unreadable)
            }
            XCTAssertEqual(try Data(contentsOf: settings), original)
        }
    }

    func testCheckSkipsFIFOWithoutOpeningIt() throws {
        let fifo = line.directory.appendingPathComponent("pipe")
        try write(["statusLine": ["command": "cat \(fifo.path)"]])
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let done = expectation(description: "check finished without a writer")
        let statusline = try XCTUnwrap(line)
        DispatchQueue.global().async {
            XCTAssertEqual(statusline.check(), .needsSetup)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        // Unblock a regressed reader so it doesn't outlive the test.
        let writer = open(fifo.path, O_WRONLY | O_NONBLOCK)
        if writer >= 0 { close(writer) }
    }

    func testQuotedPathAndMissingCompanion() throws {
        line.directory = root.appendingPathComponent("it's a $cli")
        try write(["statusLine": ["command": "cat"]])
        try line.install()
        XCTAssertEqual(try run(command(), input: "hello\n"), "hello\n")
        XCTAssertEqual(line.check(), .configured)
        let original = try command()
        try FileManager.default.removeItem(at: line.directory.appendingPathComponent("antigravity-statusline.py"))
        XCTAssertEqual(line.check(), .needsSetup)
        try line.install()
        XCTAssertEqual(try command(), original)
        XCTAssertEqual(line.check(), .configured)
    }

    func testDirnameVariantsRequireBothFiles() throws {
        let script = line.directory.appendingPathComponent("mine.sh")
        try write([:])
        try line.install()
        try write(["statusLine": ["command": script.path]])
        for dirname in [#"$(dirname "$0")"#, "$(dirname $0)", #"`dirname "$0"`"#, "`dirname $0`"] {
            try "\(dirname)/antigravity-statusline.sh\n".write(to: script, atomically: true, encoding: .utf8)
            XCTAssertEqual(line.check(), .configured, dirname)
        }
        try FileManager.default.removeItem(at: line.directory.appendingPathComponent("antigravity-statusline.py"))
        XCTAssertEqual(line.check(), .needsSetup)
    }

    func testPythonSearchProbesPathAndIgnoresTheAppleStub() throws {
        try write([:])
        let shim = root.appendingPathComponent("python3")
        let candidates = AntigravityStatusline.pythonCandidates(path: "\(root.path):/usr/bin")
        XCTAssertEqual(candidates.first, shim.path)
        XCTAssertTrue(candidates.contains("/opt/homebrew/bin/python3"))
        line.pythonPaths = [shim.path, "/usr/bin/python3"]
        try "#!/bin/sh\nexit 1\n".write(to: shim, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.path)
        XCTAssertEqual(line.check(), .missingPython)
        try "#!/bin/sh\necho 3\n".write(to: shim, atomically: false, encoding: .utf8)
        XCTAssertEqual(line.check(), .needsSetup)
    }

    func testRefreshOnlyUpgradesAnUnchangedManagedPair() throws {
        try write([:])
        line.version = "2.0"
        try line.install()
        let name = "antigravity-statusline.sh"
        let installed = line.directory.appendingPathComponent(name)
        let original = try Data(contentsOf: installed)
        let bundle = root.appendingPathComponent("bundle")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        line.bundledHooks = bundle
        try Data("new".utf8).write(to: bundle.appendingPathComponent(name))
        line.version = "3.0"
        try line.refreshInstalledHooks()
        XCTAssertEqual(try Data(contentsOf: installed), original, "Incomplete bundle")
        try Data("python".utf8).write(to: bundle.appendingPathComponent("antigravity-statusline.py"))
        for version in ["1.9", "2.0"] {
            line.version = version
            try line.refreshInstalledHooks()
            XCTAssertEqual(try Data(contentsOf: installed), original)
        }
        line.version = "3.0"
        try line.refreshInstalledHooks()
        XCTAssertEqual(try Data(contentsOf: installed), Data("new".utf8))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: installed.path))
        try FileManager.default.removeItem(at: line.directory.appendingPathComponent(".elink-statusline.json"))
        line.version = "4.0"
        try Data("other".utf8).write(to: bundle.appendingPathComponent(name))
        try line.refreshInstalledHooks()
        XCTAssertEqual(try Data(contentsOf: installed), Data("new".utf8), "Unmanaged copy")
    }

    func testRefreshIgnoresCustomFilesAndMissingSources() throws {
        try write([:])
        let hook = line.directory.appendingPathComponent("antigravity-statusline.sh")
        try line.refreshInstalledHooks()
        XCTAssertFalse(FileManager.default.fileExists(atPath: hook.path))
        try line.install()
        line.version = "99.0"
        try "mine".write(to: hook, atomically: true, encoding: .utf8)
        try line.refreshInstalledHooks()
        XCTAssertEqual(try String(contentsOf: hook, encoding: .utf8), "mine")
        line.bundledHooks = root
        XCTAssertNoThrow(try line.refreshInstalledHooks())
    }

    func testRefreshPreservesHookSymlinks() throws {
        try write([:])
        try line.install()
        let hook = line.directory.appendingPathComponent("antigravity-statusline.sh")
        let target = root.appendingPathComponent("custom.sh")
        let original = try Data(contentsOf: hook)
        try FileManager.default.moveItem(at: hook, to: target)
        try FileManager.default.createSymbolicLink(at: hook, withDestinationURL: target)
        line.version = "99.0"
        try line.refreshInstalledHooks()
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: hook.path), target.path)
        XCTAssertEqual(try Data(contentsOf: target), original)
        try write([:])
        XCTAssertEqual(line.check(), .hookConflict)
        XCTAssertThrowsError(try line.install())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: hook.path), target.path)
    }

    func testManualCopiesAreNotAdoptedAndMissingSourcesDoNotPartiallyInstall() throws {
        try write([:])
        let bundle = try XCTUnwrap(line.bundledHooks)
        let sh = "antigravity-statusline.sh"
        let python = "antigravity-statusline.py"
        let files = FileManager.default
        try files.copyItem(at: bundle.appendingPathComponent(sh), to: root.appendingPathComponent(sh))
        line.bundledHooks = root
        XCTAssertEqual(line.check(), .missingHook)
        XCTAssertThrowsError(try line.install())
        XCTAssertFalse(files.fileExists(atPath: line.directory.appendingPathComponent(sh).path))
        line.bundledHooks = bundle
        try files.copyItem(at: bundle.appendingPathComponent(python), to: line.directory.appendingPathComponent(python))
        try line.install()
        XCTAssertEqual(line.check(), .configured)
        XCTAssertFalse(files.fileExists(atPath: line.directory.appendingPathComponent(".elink-statusline.json").path))
    }

    func testSettingsSymlinkKeepsBackupOutOfDotfiles() throws {
        try write(["model": "x"])
        let target = root.appendingPathComponent("dotfile")
        let files = FileManager.default
        try files.moveItem(at: settings, to: target)
        try files.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        let original = try Data(contentsOf: target)
        try files.createSymbolicLink(at: settings, withDestinationURL: target)
        try line.install()
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: settings.path), target.path)
        XCTAssertEqual(try files.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o640)
        XCTAssertFalse(files.fileExists(atPath: target.path + ".elink-ai.bak"))
        XCTAssertEqual(try Data(contentsOf: line.directory.appendingPathComponent("settings.json.elink-ai.bak")), original)
    }

    func testNoticeAppearsOnlyWhileTheAccountIsUnknown() throws {
        var known = AgentStatus()
        known.accounts = [QuotaAccount(id: "a", label: "A", usage: ProviderUsage(), email: "me@example.test")]
        XCTAssertNotNil(UsagePresentation.antigravityNotice(.needsSetup, gemini: AgentStatus()))
        XCTAssertNil(UsagePresentation.antigravityNotice(.needsSetup, gemini: known))
        XCTAssertNil(UsagePresentation.antigravityNotice(.configured, gemini: known, message: .success))
        XCTAssertNil(UsagePresentation.antigravityNotice(.configured, gemini: AgentStatus()))
        XCTAssertEqual(UsagePresentation.antigravityNotice(.configured, gemini: AgentStatus(), message: .success), .success)
        XCTAssertEqual(UsagePresentation.antigravityNotice(.needsSetup, gemini: AgentStatus(), message: .warning("failed")),
                       .warning("failed"))
        for state in [AntigravityStatusline.State.disabled, .missingPython, .unreadable, .missingHook, .hookConflict] {
            XCTAssertEqual(UsagePresentation.antigravityNotice(state, gemini: AgentStatus()),
                           .warning(try XCTUnwrap(state.error).localizedDescription))
        }
    }
}
