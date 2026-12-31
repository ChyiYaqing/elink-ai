import XCTest
import HarnessKit

final class HarnessTests: XCTestCase {
    func testAgyProgressRequiresACompletedToolStep() {
        var transcript = Transcript(.agy)
        func step(_ type: String, _ state: String, _ index: Int) {
            let row = #"{"event":"step_update","step_update":{"step_type":"\#(type)","state":"\#(state)","step_index":\#(index)}}"#
            transcript.consume(Data(row.utf8))
        }
        step("user_input", "DONE", 0)
        step("agent_response", "DONE", 1)
        step("tool", "ACTIVE", 2)
        step("tool", "ERROR", 2)
        XCTAssertEqual(transcript.tools, 0)
        step("tool", "DONE", 3)
        step("tool", "DONE", 3)
        step("agent_response", "DONE", 4)
        XCTAssertEqual(transcript.tools, 1)
        step("tool", "DONE", 5)
        XCTAssertEqual(transcript.tools, 2)
    }

    func testClaudeProgressRequiresMatchingCompletedToolCalls() {
        var transcript = Transcript(.claude)
        let result = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"a","content":"OK"}]}}"#
        transcript.consume(Data(result.utf8))
        transcript.consume(Data(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"a"},{"type":"tool_use","id":"b"}]}}"#.utf8))
        XCTAssertEqual(transcript.tools, 0)
        transcript.consume(Data(result.utf8))
        transcript.consume(Data(result.utf8))
        XCTAssertEqual(transcript.tools, 1)
        transcript.consume(Data(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"b","content":"value"}]}}"#.utf8))
        XCTAssertEqual(transcript.tools, 2)
    }

    func testFinalReportMustAgreeWithLastMessageAndCannotContainFailures() throws {
        let cases: [(HarnessID, String, String)] = [
            (.claude, #"{"type":"assistant","message":{"content":"approve"}}"#,
             #"{"type":"result","is_error":false,"result":"deny"}"#),
            (.grok, #"{"type":"assistant","content":"approve"}"#,
             #"{"type":"result","subtype":"success","is_error":false,"result":"deny"}"#),
            (.agy, #"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"approve"}}"#,
             #"{"event":"result","result":{"status":"SUCCESS","response":"deny"}}"#),
            (.codex, #"{"type":"item.completed","item":{"type":"agent_message","text":"approve"}}"#,
             #"{"type":"turn.completed","is_error":true}"#),
            (.codex, #"{"type":"item.completed","item":{"type":"agent_message","text":"approve"}}"#,
             #"{"type":"turn.completed","errors":"failed"}"#),
        ]
        for (cli, message, end) in cases {
            var transcript = Transcript(cli)
            transcript.consume(Data(message.utf8))
            transcript.consume(Data(end.utf8))
            XCTAssertThrowsError(try transcript.finish(exit: 0, cancelled: false, drained: true), "\(cli)")
        }
        var transcript = Transcript(.codex)
        for row in [#"{"type":"item.completed","item":{"type":"agent_message","id":"a","phase":"commentary","text":"wait"}}"#,
                    #"{"type":"item.completed","item":{"type":"agent_message","id":"b","phase":"final_answer","text":"deny"}}"#,
                    #"{"type":"turn.completed"}"#] { transcript.consume(Data(row.utf8)) }
        XCTAssertEqual(try transcript.finish(exit: 0, cancelled: false, drained: true), "deny")
    }

    func testOnlyOneExplicitTopLevelSuccessAfterDrain() throws {
        let cases: [(HarnessID, String, String, String)] = [
            (.claude, #"{"type":"assistant","message":{"content":"合成"}}"#,
             #"{"type":"result","is_error":false}"#, #"{"type":"result","is_error":true,"subtype":"success"}"#),
            (.codex, #"{"type":"item.completed","item":{"type":"agent_message","text":"合成"}}"#,
             #"{"type":"turn.completed"}"#, #"{"type":"turn.failed"}"#),
            (.agy, #"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"合成"}}"#,
             #"{"event":"result","result":{"status":"SUCCESS"}}"#, #"{"event":"result","result":{"error":"failed"}}"#),
            (.grok, #"{"type":"assistant","content":"合成"}"#, #"{"type":"result","subtype":"success","is_error":false}"#,
             #"{"type":"result","is_error":false}"#),
        ]
        for (cli, message, end, failure) in cases {
            let valid = Data((message + "\n" + end).utf8)
            for split in 0...valid.count {
                var transcript = Transcript(cli)
                let lines = OutputLines { transcript.consume($0) }
                lines.append(valid.prefix(split))
                lines.append(valid.dropFirst(split))
                lines.finish()
                XCTAssertEqual(try transcript.finish(exit: 0, cancelled: false, drained: true), "合成")
                XCTAssertThrowsError(try transcript.finish(exit: 1, cancelled: false, drained: true))
                XCTAssertThrowsError(try transcript.finish(exit: 0, cancelled: true, drained: true))
                XCTAssertThrowsError(try transcript.finish(exit: 0, cancelled: false, drained: false))
            }
            for suffix in [[], ["{"], ["{", end], [failure], [end, failure], [failure, end],
                           [end, end], [end, "{"], [#"{"type":"result","is_error":0}"#],
                           [#"{"type":"result","parent_tool_use_id":"sub","is_error":false}"#]] {
                var transcript = Transcript(cli)
                for line in [message] + suffix { transcript.consume(Data(line.utf8)) }
                XCTAssertThrowsError(try transcript.finish(exit: 0, cancelled: false, drained: true),
                                     "\(cli) \(suffix)")
            }
        }
    }

    func testOnlyImplementerHasWriteFlags() {
        for cli in HarnessID.allCases {
            for role in [HarnessRole.plan, .review, .implement] {
                let args = cli.arguments(resume: nil, promptFile: "private", model: "chosen", role: role)
                if cli == .codex {
                    XCTAssertEqual(args.prefix(2), ["app-server", "--stdio"])
                    XCTAssertFalse(args.contains("danger-full-access"))
                    continue // 模型和角色由 thread/start 传递。
                }
                XCTAssertTrue(args.contains("chosen"))
                XCTAssertFalse(args.contains("--dangerously-skip-permissions"))
                XCTAssertEqual(!Set(args).isDisjoint(with: ["acceptEdits", "accept-edits"]), role == .implement)
            }
        }
    }
}
