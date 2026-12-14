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
        line = AntigravityStatusline(directory: root.appendingPathComponent("cli"), bundledHooks: hooks,
                                     pythonPaths: ["/bin/sh"])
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
        XCTAssertThrowsError(try line.install())
        XCTAssertEqual(try command(), "mine")

        line.pythonPaths = []
        try write(["statusLine": ["command": "mine"]])
        XCTAssertThrowsError(try line.install())
        XCTAssertEqual(try command(), "mine")
    }

    func testRefreshUpdatesOnlyAnInstalledHook() throws {
        try write([:])
        let hook = line.directory.appendingPathComponent("antigravity-statusline.sh")
        try line.refreshInstalledHooks()
        XCTAssertFalse(FileManager.default.fileExists(atPath: hook.path))
        try line.install()
        try "old".write(to: hook, atomically: true, encoding: .utf8)
        try line.refreshInstalledHooks()
        XCTAssertNotEqual(try String(contentsOf: hook, encoding: .utf8), "old")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: hook.path))
    }

    func testNoticeAppearsOnlyWhileTheAccountIsUnknownAndFixable() {
        var known = AgentStatus()
        known.accounts = [QuotaAccount(id: "a", label: "A", usage: ProviderUsage(), email: "me@example.test")]
        XCTAssertNotNil(UsagePresentation.antigravityNotice(.needsSetup, gemini: AgentStatus()))
        XCTAssertNil(UsagePresentation.antigravityNotice(.needsSetup, gemini: known))
        XCTAssertNil(UsagePresentation.antigravityNotice(.configured, gemini: AgentStatus()))
    }
}
