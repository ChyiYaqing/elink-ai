import XCTest
import HarnessKit
import WorkflowProtocol
@testable import ElinkWorkflowService

final class InvocationTests: XCTestCase {
    func testInstalledHelpWithoutNetworkOrAccountsWhenRequested() throws {
        guard ProcessInfo.processInfo.environment["ELINK_WORKFLOW_LOCAL_HELP"] == "1" else {
            throw XCTSkip("按需在断网沙箱中读取本机 CLI 帮助")
        }
        let f = try Fixture()
        try f.requireSandbox()
        for cli in HarnessID.allCases {
            let binary = try XCTUnwrap(LocalHarness.executable(cli), cli.rawValue)
            let work = try f.root.directory("empty-" + cli.rawValue)
            let home = try f.root.directory("home-" + cli.rawValue)
            let help = cli == .codex ? ["app-server", "--help"] : ["--help"]
            let invocation = Sandbox.arguments(worktree: work, home: home, binary: binary, role: nil)
            let result = try f.execution.run(Sandbox.path, invocation + help, in: work,
                                             environment: Sandbox.environment(home: home), timeout: 15)
            XCTAssertEqual(result.code, 0, "\(cli.rawValue) --help · \(result.diagnostic.prefix(350))")
            let text = result.text + result.diagnostic
            let flags = cli.arguments(resume: nil, promptFile: "file", role: .implement).filter { $0.hasPrefix("--") }
            let missing = flags.filter { !text.contains($0) }
            XCTAssertTrue(missing.isEmpty, "\(cli.rawValue) · \(missing)")
        }
    }

    func testDrainWaitsForEndOfBothPipesAfterShortIdleInterval() throws {
        // 父进程退出前，子进程已接手管道。一次 poll 超时无法证明写端已关闭。
        let code = """
        import os, time
        r, w = os.pipe()
        if os.fork() == 0:
            os.setsid()
            os.write(w, b'1')
            time.sleep(0.45)
            os.write(1, b'last line')
            os.write(2, b'diagnostic')
            os._exit(0)
        os.read(r, 1)
        """
        let root = FileManager.default.temporaryDirectory
        var bytes = Data()
        let result = try ManagedProcess().run(binary: "/usr/bin/python3", directory: root,
            environment: Sandbox.environment(home: root), arguments: { _ in ["-c", code] }) { bytes.append($0) }
        XCTAssertEqual(result.exit, 0)
        XCTAssertTrue(result.drained)
        XCTAssertEqual(bytes, Data("last line".utf8))
        XCTAssertEqual(result.stderr, "diagnostic")
    }

    func testOfflineExecutablesPassOnlyTheIntendedDataAndRole() throws {
        let f = try Fixture()
        try f.requireSandbox()
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        try git.prepare(base: f.base)
        let programs: [(HarnessID, String, String)] = [
            (.claude, #"{"type":"assistant","message":{"content":"OK"}}"#, #"{"type":"result","is_error":false}"#),
            (.codex, CodexFixture.answer, CodexFixture.end),
            (.agy, #"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"OK"}}"#,
             #"{"event":"result","result":{"status":"SUCCESS"}}"#),
            (.grok, #"{"type":"assistant","content":"OK"}"#, #"{"type":"result","subtype":"success","is_error":false}"#),
        ]
        let outside = f.root.appendingPathComponent("outside")
        try Data("private".utf8).write(to: outside)
        let user = try f.root.directory("synthetic-user")
        for name in ["codex", "grok"] {
            let dir = try user.directory("." + name)
            try Data("fixture-\(name)".utf8).write(to: dir.appendingPathComponent("auth.json"))
        }
        for (cli, message, end) in programs {
            let file = f.root.appendingPathComponent("fake-" + cli.rawValue)
            let read = cli == .codex ? CodexFixture.handshake + """

            case "$thread" in *'"model":"demo"'*) ;; *) exit 39;; esac
            set -- "$thread"
            """ : """
            case "$*" in *--model\\ demo*) ;; *) exit 9;; esac
            text=$(cat)
            """
            let script = """
            #!/bin/sh
            set -eu
            case "$*" in *ELINK_SYNTHETIC*) exit 8;; esac
            \(read)
            if [ "\(cli.rawValue)" = grok ]; then
                [ -z "$text" ] || exit 10
                for arg in "$@"; do
                    if [ -f "$arg" ]; then
                        [ "$(stat -f %Lp "$arg")" = 600 ] || exit 11
                        text=$(cat "$arg")
                    fi
                done
            fi
            case "$text" in *ELINK_SYNTHETIC*) ;; *) exit 12;; esac
            [ -f task.py ] || exit 13
            if cat .git >/dev/null 2>&1; then exit 14; fi
            if cat '\(outside.path)' >/dev/null 2>&1; then exit 15; fi
            if (echo write >> '\(outside.path)') 2>/dev/null; then exit 16; fi
            if (echo write >> .git) 2>/dev/null; then exit 17; fi
            if (echo write > test_goal.py) 2>/dev/null; then exit 24; fi
            if (echo write > outside.py) 2>/dev/null; then exit 25; fi
            [ -z "${OPENAI_API_KEY-}${XAI_API_KEY-}${ANTHROPIC_API_KEY-}${GEMINI_API_KEY-}" ] || exit 20
            for provider in codex grok; do
                account="\(user.path)/.$provider/auth.json"
                if [ "$provider" = "\(cli.rawValue)" ]; then
                    [ "$(cat "$HOME/.$provider/auth.json")" = "fixture-$provider" ] || exit 21
                    if (echo write >> "$account") 2>/dev/null; then exit 22; fi
                elif cat "$account" >/dev/null 2>&1; then exit 23; fi
            done
            if (echo ok > new.py) 2>/dev/null; then writable=yes; else writable=no; fi
            case "$*" in *acceptEdits*|*accept-edits*|*workspace-write*) [ "$writable" = yes ] || exit 18;;
              *) [ "$writable" = no ] || exit 19;; esac
            echo '\(message)'
            echo '\(end)'
            """
            try Data(script.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            for role in [HarnessRole.plan, .implement, .review] {
                try git.withTree(f.base) { tree in
                    let response = try LocalHarness().invoke(Seat(cli, model: "demo"), role: role, prompt: "ELINK_SYNTHETIC",
                                                             in: tree, workspace: git, binary: file.path, user: user)
                    XCTAssertEqual(response.text, "OK")
                    XCTAssertEqual(FileManager.default.fileExists(atPath: tree.appendingPathComponent("new.py").path),
                                   role == .implement)
                }
            }
        }
        XCTAssertEqual(try String(contentsOf: outside), "private")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: git.root.appendingPathComponent("invocations").path).isEmpty)
    }

    func testNativeLoginRejectsMissingOrRedirectedFiles() throws {
        let f = try Fixture()
        let user = try f.root.directory("user")
        let home = try f.root.directory("invocation")
        XCTAssertThrowsError(try CLILogin.prepare(for: .grok, user: user, home: home))
        let link = try user.directory(".codex").appendingPathComponent("auth.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.repo.appendingPathComponent("task.py"))
        XCTAssertThrowsError(try CLILogin.prepare(for: .codex, user: user, home: home))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
    }
}
