import XCTest
import HarnessKit
import WorkflowProtocol
@testable import ElinkWorkflowService

enum CodexFixture {
    // 每一步都等请求，防止预录输出掩盖标准输入已关闭或请求乱序。
    static let handshake = #"""
    case "$*" in *app-server*--stdio*) ;; *) exit 30;; esac
    IFS= read -r init
    case "$init" in *initialize*) ;; *) exit 31;; esac
    echo '{"id":1,"result":{"userAgent":"fixture"}}'
    IFS= read -r initialized
    IFS= read -r thread
    case "$thread" in *thread/start*) ;; *) exit 32;; esac
    case "$thread" in *'"ephemeral":true'*) ;; *) exit 33;; esac
    echo '{"id":2,"result":{"thread":{"id":"t","ephemeral":true},"approvalPolicy":"never","model":"demo"}}'
    IFS= read -r text
    case "$text" in *turn/start*) ;; *) exit 34;; esac
    case "$text" in *'"threadId":"t"'*) ;; *) exit 35;; esac
    case "$text" in *'"type":"externalSandbox"'*) ;; *) exit 36;; esac
    case "$text" in *'"networkAccess":"restricted"'*) ;; *) exit 37;; esac
    case "$text" in *'"approvalPolicy":"never"'*) ;; *) exit 38;; esac
    echo '{"id":3,"result":{"turn":{"id":"r","status":"inProgress"}}}'
    echo '{"method":"turn/started","params":{"threadId":"t","turn":{"id":"r","status":"inProgress"}}}'
    """#
    static let answer = #"{"method":"item/completed","params":{"threadId":"t","turnId":"r","item":{"id":"m","type":"agentMessage","text":"OK","phase":"final_answer"}}}"#
    static let end = #"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"r","status":"completed","error":null}}}"#
}

final class CodexTurnTests: XCTestCase {
    func testInstalledCodexExecutesOnlyAuthorizedFilesWhenRequested() throws {
        guard ProcessInfo.processInfo.environment["ELINK_WORKFLOW_LOCAL_HELP"] == "1" else {
            throw XCTSkip("按需使用空账户目录和本机 Codex 执行离线命令")
        }
        let f = try Fixture()
        try f.requireSandbox()
        let binary = try XCTUnwrap(LocalHarness.executable(.codex))
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        try git.prepare(base: f.base)
        for role in [HarnessRole.plan, .review, .implement] {
            try git.withTree(f.base) { tree in
                let home = try f.root.directory("empty-" + role.rawValue)
                let args = Sandbox.arguments(worktree: tree, home: home, binary: binary, role: role, paths: f.card.paths)
                    + HarnessID.codex.arguments(resume: nil, promptFile: nil, role: role)
                let script = """
                [ "$(cat task.py)" = 'value = 0' ] || exit 10
                if (echo denied > test_goal.py) 2>/dev/null; then exit 11; fi
                if (echo denied >> .git) 2>/dev/null; then exit 12; fi
                if (echo allowed > task.py) 2>/dev/null; then echo write; else echo read; fi
                """
                let pipe = Pipe()
                let writer = pipe.fileHandleForWriting
                XCTAssertEqual(fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1), 0)
                func send(_ row: [String: Any]) throws {
                    try writer.write(contentsOf: JSONSerialization.data(withJSONObject: row) + Data([10]))
                }
                try send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "elink_offline", "version": "1"]]])
                var reply: [String: Any]?
                let lines = OutputLines { line in
                    do {
                        let row = try JSONSerialization.jsonObject(with: line) as? [String: Any]
                        if row?["id"] as? Int == 1 {
                            try send(["method": "initialized", "params": [:]])
                            try send(["id": 2, "method": "command/exec", "params": [
                                "cwd": tree.physicalPath, "command": ["/bin/sh", "-c", script],
                                "sandboxPolicy": CodexTurn.policy, "timeoutMs": 5000
                            ]])
                        } else if row?["id"] as? Int == 2 {
                            reply = row?["result"] as? [String: Any]
                            try writer.close()
                        }
                    } catch { XCTFail(error.localizedDescription); try? writer.close() }
                }
                let result = try f.execution.run(Sandbox.path, args, in: tree, environment: Sandbox.environment(home: home),
                                                 inputStream: pipe.fileHandleForReading, timeout: 20, onChunk: lines.append)
                lines.finish()
                XCTAssertEqual(result.code, 0, result.diagnostic)
                XCTAssertEqual(reply?["exitCode"] as? Int, 0, role.rawValue)
                XCTAssertEqual(reply?["stdout"] as? String, role == .implement ? "write\n" : "read\n")
                XCTAssertEqual(try String(contentsOf: tree.appendingPathComponent("test_goal.py")), Fixture.test)
            }
        }
    }

    func testOnlyCompleteMatchingTurnProducesAnAnswer() throws {
        let f = try Fixture()
        try f.requireSandbox()
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        try git.prepare(base: f.base)
        try git.withTree(f.base) { tree in
            func run(_ rows: [String]) throws -> AgentResponse {
                let file = f.root.appendingPathComponent("mock-\(UUID().uuidString)")
                let script = "#!/bin/sh\nset -eu\n" + CodexFixture.handshake + "\n" +
                    rows.map { "printf '%s\\n' '\($0)'" }.joined(separator: "\n") + "\n"
                try Data(script.utf8).write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
                return try LocalHarness().invoke(Seat(.codex), role: .review, prompt: "synthetic", in: tree,
                                                 workspace: git, binary: file.path)
            }
            let answer = CodexFixture.answer
            let end = CodexFixture.end
            let progress = answer.replacingOccurrences(of: "final_answer", with: "commentary")
                .replacingOccurrences(of: #""id":"m""#, with: #""id":"progress""#)
            let result = try run([progress, answer, end])
            XCTAssertEqual(result.text, "OK")
            XCTAssertEqual(result.model, "demo")
            let failed = end.replacingOccurrences(of: #""status":"completed""#, with: #""status":"failed""#)
            let other = answer.replacingOccurrences(of: #""turnId":"r""#, with: #""turnId":"other""#)
            let mismatch = end.replacingOccurrences(of: #""error":null"#, with:
                #""items":[{"id":"m","type":"agentMessage","phase":"final_answer","text":"different"}]"#)
            let implicit = answer.replacingOccurrences(of: #","phase":"final_answer""#, with: "")
            let unphased = answer.replacingOccurrences(of: #""final_answer""#, with: "null")
            let conflicting = unphased.replacingOccurrences(of: "OK", with: "REJECT")
            let earlier = conflicting.replacingOccurrences(of: #""id":"m""#, with: #""id":"first""#)
            XCTAssertEqual(try run([earlier, implicit, end]).text, "OK")
            let otherText = mismatch.replacingOccurrences(of: #""phase":"final_answer""#, with: #""phase":null"#)
            let matching = otherText.replacingOccurrences(of: "different", with: "OK")
            XCTAssertEqual(try run([implicit, matching]).text, "OK")
            func snapshot(_ view: String, _ items: String) -> String {
                end.replacingOccurrences(of: #""error":null"#, with: #""itemsView":"\#(view)","items":[\#(items)]"#)
            }
            let final = #"{"type":"agentMessage","id":"m","phase":"final_answer","text":"OK"}"#
            let excluded = final.replacingOccurrences(of: "final_answer", with: "commentary")
            let partial = excluded.replacingOccurrences(of: "commentary", with: "partial_answer")
            let hidden = snapshot("notLoaded", "")
            XCTAssertEqual(try run([implicit, hidden]).text, "OK")
            XCTAssertEqual(try run([progress, implicit, snapshot("summary", final)]).text, "OK")
            let note = excluded.replacingOccurrences(of: #""id":"m""#, with: #""id":"progress""#)
            XCTAssertEqual(try run([progress, answer, snapshot("full", note + "," + final)]).text, "OK")
            for view in ["summary", "full"] {
                for items in ["", excluded, partial, excluded + "," + final,
                              excluded.replacingOccurrences(of: "OK", with: "REJECT")] {
                    XCTAssertThrowsError(try run([implicit, snapshot(view, items)]), "\(view) · \(items)")
                }
            }
            for rows in [[answer], [progress, end], [answer, answer, end], [answer, mismatch],
                         [progress.replacingOccurrences(of: "progress", with: "m"), answer, end],
                         [implicit, matching.replacingOccurrences(of: "null", with: #""commentary""#)],
                         [implicit, snapshot("notLoaded", final)], [implicit, snapshot("unknown", final)],
                         [conflicting, unphased, end], [conflicting, implicit, end], [conflicting, answer, end],
                         [implicit, matching.replacingOccurrences(of: #""id":"m""#, with: #""id":"other""#)],
                         [implicit, otherText], [unphased, otherText], [answer, otherText],
                         [implicit, otherText.replacingOccurrences(of: #""phase":null,"#, with: "")],
                         [answer, end, end], [other, end], [answer, failed],
                         [answer, end, "{"], [answer, #"{"id":99,"method":"permission","params":{}}"#, end],
                         [answer, end.replacingOccurrences(of: #""threadId":"t""#, with: #""threadId":"other""#)]] {
                XCTAssertThrowsError(try run(rows))
            }
        }
    }
}
