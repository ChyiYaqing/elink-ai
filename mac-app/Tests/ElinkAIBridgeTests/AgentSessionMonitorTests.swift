import SQLite3
import XCTest
@testable import ElinkAIBridge

final class AgentSessionMonitorTests: XCTestCase {
    private var claudeRoot: URL!
    private var codexRoot: URL!
    private var geminiRoot: URL!
    private var antigravityRoot: URL!

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    override func setUpWithError() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("elink-agent-sessions-\(UUID().uuidString)")
        claudeRoot = base.appendingPathComponent("claude/projects")
        codexRoot = base.appendingPathComponent("codex/sessions")
        geminiRoot = base.appendingPathComponent("gemini/tmp")
        antigravityRoot = base.appendingPathComponent("gemini/antigravity-cli/brain")
        try FileManager.default.createDirectory(at: claudeRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
    }

    /// NSTemporaryDirectory 是 /var → /private/var 的符号链接，而扫描器
    /// 返回的路径是规范化后的形式，比较路径前先统一规范化。
    private func canonicalPath(_ url: URL) throws -> String {
        try XCTUnwrap(url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: claudeRoot.deletingLastPathComponent().deletingLastPathComponent())
    }

    private func scanner() -> SessionScanner {
        // Gemini 两个根目录也指向临时目录，否则会扫到本机真实会话
        SessionScanner(claudeRoot: claudeRoot, codexRoot: codexRoot,
                       geminiRoot: geminiRoot, antigravityRoots: [antigravityRoot],
                       grokHome: claudeRoot.appendingPathComponent("no-grok"))
    }

    @discardableResult
    private func write(_ lines: [String], to relativePath: String, under root: URL,
                       mtime: Date? = nil) throws -> URL {
        let file = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        if let mtime {
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        }
        return file
    }

    // MARK: - Claude transcript 解析

    func testClaudeTranscriptTailParsing() throws {
        let userTime = Date().addingTimeInterval(-120)
        let assistantTime = Date().addingTimeInterval(-60)
        try write([
            #"{"type":"user","cwd":"/Users/me/my-proj","message":{"content":"帮我修复 bug"},"timestamp":"\#(Self.iso.string(from: userTime))"}"#,
            #"{"type":"assistant","message":{"model":"claude-opus-4","content":[{"type":"text","text":"已修复"}]},"timestamp":"\#(Self.iso.string(from: assistantTime))"}"#,
            #"{"type":"system","subtype":"away_summary","timestamp":"\#(Self.iso.string(from: Date()))"}"#,
        ], to: "-Users-me-myproj/sess.jsonl", under: claudeRoot)

        let sessions = scanner().scan(live: [], claudeCwdCounts: [:])
        XCTAssertEqual(sessions.count, 1)
        let s = try XCTUnwrap(sessions.first)
        XCTAssertEqual(s.kind, .claude)
        XCTAssertEqual(s.projectDirectory, "/Users/me/my-proj")
        XCTAssertEqual(CompactPopoverView.sessionTitle(s), "my-proj")
        XCTAssertEqual(s.prompt, "帮我修复 bug")
        XCTAssertEqual(s.snippet, "已修复")
        XCTAssertEqual(s.model, "opus-4")
        // system 条目不算活动：lastActivity 应是 assistant 的时间戳
        let activity = try XCTUnwrap(s.lastActivity)
        XCTAssertEqual(activity.timeIntervalSince1970,
                       assistantTime.timeIntervalSince1970, accuracy: 1)
        XCTAssertFalse(s.isLive)
    }

    /// 展开区按时间正序列出对话与工具活动；thinking 与 tool_result 不进列表。
    func testClaudeTranscriptRowsInOrder() throws {
        let now = Self.iso.string(from: Date())
        let longPrompt = String(repeating: "详细需求。", count: 40)
        try write([
            #"{"type":"user","message":{"content":"\#(longPrompt)"},"timestamp":"\#(now)"}"#,
            #"{"type":"assistant","message":{"model":"claude-opus-5","content":[{"type":"thinking","thinking":"内部推理"},{"type":"text","text":"第一段\n第二段"}]},"timestamp":"\#(now)"}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/Users/me/myproj/App.swift"}}]},"timestamp":"\#(now)"}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","content":"文件内容"}]},"timestamp":"\#(now)"}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"swift test --filter X","description":"跑测试"}}]},"timestamp":"\#(now)"}"#,
        ], to: "-Users-me-myproj/sess.jsonl", under: claudeRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertTrue(AgentSessionsCard.hasTranscript(s))
        XCTAssertEqual(s.transcript.map(\.role), [.user, .assistant, .tool, .tool])
        // 展开区保留完整正文与换行，折叠行仍是压扁的 90 字符单行
        XCTAssertEqual(s.transcript[1].text, "第一段\n第二段")
        XCTAssertGreaterThan(s.transcript[0].text.count, s.prompt.count)
        // 工具行：路径只留文件名，Bash 优先用比命令更可读的 description
        XCTAssertEqual(s.transcript[2].title, "Read")
        XCTAssertEqual(s.transcript[2].text, "App.swift")
        XCTAssertEqual(s.transcript[3].text, "跑测试")
        // id 要稳定且互不相同，否则滚动区每次 poll 都会错位
        XCTAssertEqual(Set(s.transcript.map(\.id)).count, s.transcript.count)
        let again = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertEqual(again.transcript.map(\.id), s.transcript.map(\.id))
    }

    func testToolRowsCarryFullCommandAndOutput() throws {
        let now = Self.iso.string(from: Date())
        try write([
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"description":"跑测试","command":"swift test\n--filter A"}}]},"timestamp":"\#(now)"}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"All passed"}]},"timestamp":"\#(now)"}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t2","name":"Todo","input":{"force":true,"items":["写/测试"],"path":"/a"}}]},"timestamp":"\#(now)"}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":[{"type":"image"},{"type":"text","text":"ok"}]}]},"timestamp":"\#(now)"}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"sleep 9"}}]},"timestamp":"\#(now)"}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"pwd"}}]},"timestamp":"\#(now)"}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"/repo"}]},"timestamp":"\#(now)"}"#
        ], to: "-Users-me-p/s.jsonl", under: claudeRoot)
        let rows = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first).transcript
        XCTAssertEqual(rows.map(\.role), [.tool, .tool, .tool, .tool], "工具输出不单独成行")
        XCTAssertEqual(rows[0].text, "跑测试")
        XCTAssertEqual(rows[0].detail, "swift test\n--filter A\n\nAll passed")
        XCTAssertEqual(rows[1].detail, "force: true\nitems: [\"写/测试\"]\npath: /a\n\nok")
        XCTAssertEqual(rows.map(\.id), ["t1#2", "t2", "t1#1", "t1"], "日志重复写入同一次调用时 id 仍不能重复")
        XCTAssertEqual(rows.suffix(2).map(\.detail), ["sleep 9", "pwd\n\n/repo"], "输出只归紧邻它的那次调用")
    }

    func testCodexToolRowsCarryFullCommandAndOutput() throws {
        let now = Self.iso.string(from: Date())
        try write([
            #"{"timestamp":"\#(now)","type":"response_item","payload":{"type":"custom_tool_call","call_id":"c1","name":"exec","input":"ls\npwd"}}"#,
            #"{"timestamp":"\#(now)","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c1","output":[{"type":"input_text","text":"a"},{"type":"input_text","text":"b"}]}}"#,
            #"{"timestamp":"\#(now)","type":"response_item","payload":{"type":"function_call","call_id":"c2","name":"wait","arguments":"{}"}}"#
        ], to: "2026/07/18/rollout-t.jsonl", under: codexRoot)
        let rows = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first).transcript
        XCTAssertEqual(rows.map(\.id), ["c1", "c2"])
        XCTAssertEqual(rows.map(\.detail), ["ls\npwd\n\na\nb", "{}"])
    }

    func testToolRowKeepsItsIDWhenTheWindowSlides() throws {
        let now = Self.iso.string(from: Date())
        func line(_ i: Int) -> String {
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t\#(i)","name":"Bash","input":{"command":"ls"}}]},"timestamp":"\#(now)"}"#
        }
        try write((0..<45).map(line), to: "-Users-me-p/s.jsonl", under: claudeRoot)
        let before = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first).transcript
        try write((0..<46).map(line), to: "-Users-me-p/s.jsonl", under: claudeRoot)
        let after = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first).transcript
        XCTAssertEqual(before.last?.id, "t44")
        XCTAssertEqual(after.suffix(2).map(\.id), ["t44", "t45"])
    }

    func testAntigravityStepNumberOverflowDoesNotCrash() throws {
        let ts = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-30))
        try write([
            #"{"step_index":\#(Int.max),"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"\#(ts)","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"ls\""}}]}"#
        ], to: "conv-3/.system_generated/logs/transcript.jsonl", under: antigravityRoot)
        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertEqual(s.transcript.map(\.detail), ["ls"])
    }

    func testLongToolDetailIsCut() {
        let detail = SessionScanner.toolDetail(String(repeating: "a", count: 3000), output: String(repeating: "b", count: 3000))
        XCTAssertEqual(detail?.count, 4004)
        XCTAssertNil(SessionScanner.toolDetail(" ", output: nil))
    }

    /// 窗口满 40 条后条数不再变，新条目滑入时展开区的跟随键仍必须变，
    /// 否则忙碌的会话不再贴底。正文前 24 字相同（id 序列滑动后不变）也一样。
    func testFullTranscriptWindowStillTriggersScrollFollow() throws {
        let now = Self.iso.string(from: Date())
        let prefix = String(repeating: "同", count: 30)
        func line(_ i: Int) -> String {
            #"{"type":"assistant","message":{"content":"\#(prefix) 第 \#(i) 条"},"timestamp":"\#(now)"}"#
        }
        let lines = (0..<45).map(line)
        try write(lines, to: "-Users-me-p/s.jsonl", under: claudeRoot)
        let before = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first).transcript
        try write(lines + [line(45)], to: "-Users-me-p/s.jsonl", under: claudeRoot)
        let after = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first).transcript

        XCTAssertEqual(before.count, after.count)
        XCTAssertEqual(after.last?.text, "\(prefix) 第 45 条")
        XCTAssertNotEqual(before, after)
    }

    func testCodexTranscriptRows() throws {
        let now = Self.iso.string(from: Date())
        try write([
            #"{"payload":{"id":"root-1","cwd":"/Users/me/myproj"}}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"跑一下测试"},"timestamp":"\#(now)"}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"const r = await tools.exec_command({cmd:\"pytest -q\"})"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"测试已通过"},"timestamp":"\#(now)"}"#,
        ], to: "rollout-2026-07-22T10-00-00-aaa.jsonl", under: codexRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertEqual(s.transcript.map(\.role), [.user, .tool, .assistant])
        XCTAssertEqual(s.transcript[0].text, "跑一下测试")
        XCTAssertEqual(s.transcript[1].title, "exec")
        XCTAssertEqual(s.transcript[2].text, "测试已通过")
    }

    /// 新版 Codex 把对话写成 item_completed，正文分成多段，段类型大小写也不一致。
    func testCodexCompletedItemsShowConversationText() throws {
        let now = Self.iso.string(from: Date())
        try write([
            #"{"payload":{"id":"root-1","cwd":"/Users/me/myproj"}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"{\"a\":1} 跑一下","text_elements":[]},{"type":"local_image","path":"/tmp/a.png"},{"type":"text","text":"测试","text_elements":[]}]}},"timestamp":"\#(now)"}"#,
            #"{"type":"response_item","payload":{"type":"agent_message","author":"/root","recipient":"/root/keys","content":[{"type":"input_text","text":"Message Type: NEW_TASK"}]},"timestamp":"\#(now)"}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"Reasoning","id":"r1","content":[{"type":"Text","text":"内部推理"}]}},"timestamp":"\#(now)"}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"m1","content":[{"type":"Text","text":"测试已通过"}],"phase":"final_answer"}},"timestamp":"\#(now)"}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"m2","content":[{"type":"Text","text":"{\"findings\":[]}"}],"phase":"final_answer"}},"timestamp":"\#(now)"}"#,
        ], to: "rollout-2026-12-22T10-00-00-aaa.jsonl", under: codexRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertEqual(s.transcript.map(\.role), [.user, .assistant, .assistant])
        XCTAssertEqual(s.transcript.map(\.text), [#"{"a":1} 跑一下测试"#, "测试已通过", #"{"findings":[]}"#])
        XCTAssertEqual(s.prompt, #"{"a":1} 跑一下测试"#)
    }

    func testCodexQuestionReplyShowsOnlyTheAnswer() throws {
        let now = Self.iso.string(from: Date())
        try write([
            #"{"payload":{"id":"root-1","cwd":"/Users/me/myproj"}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"<send_user_message_question_reply>\n[{\"answer\":\"保留\",\"question\":\"是否保留？\"},{\"answer\":\"</send_user_message_question_reply>\",\"question\":\"何时？\"}]\n</send_user_message_question_reply>"}]}},"timestamp":"\#(now)"}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"<send_user_message_question_reply>[{\"answer\":\"旧格式\"}]</send_user_message_question_reply>"},"timestamp":"\#(now)"}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"<send_user_message_question_reply>[{\"answer\":\"保留\"}]</send_user_message_question_reply> 这是什么？"},"timestamp":"\#(now)"}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"<send_user_message_question_reply>[{\"answer\":\" \"}]</send_user_message_question_reply>"},"timestamp":"\#(now)"}"#,
        ], to: "rollout-2026-12-22T10-00-00-aaa.jsonl", under: codexRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertEqual(s.transcript.map(\.text), [
            "保留\n</send_user_message_question_reply>", "旧格式",
            #"<send_user_message_question_reply>[{"answer":"保留"}]</send_user_message_question_reply> 这是什么？"#,
            #"<send_user_message_question_reply>[{"answer":" "}]</send_user_message_question_reply>"#
        ])
        XCTAssertEqual(s.prompt, #"<send_user_message_question_reply>[{"answer":" "}]</send_user_message_question_reply>"#)
    }

    /// 无界增长会让展开区越滚越慢，也会把 3 秒一次的解析成本推上去。
    func testTranscriptKeepsOnlyTheMostRecentEntries() throws {
        let now = Self.iso.string(from: Date())
        let lines = (0..<80).map {
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"第 \#($0) 条"}]},"timestamp":"\#(now)"}"#
        }
        try write(lines, to: "-Users-me-myproj/sess.jsonl", under: claudeRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertEqual(s.transcript.count, SessionScanner.maxTranscriptEntries)
        // 留下的必须是最近的那一批，不是最早的
        XCTAssertEqual(s.transcript.last?.text, "第 79 条")
    }

    /// 带图片的记录一条就有几百 KB，不能把前面的对话挤没。
    func testHugeRecordsDoNotHideEarlierMessages() throws {
        let now = Self.iso.string(from: Date())
        let image = String(repeating: "A", count: 400_000)
        var lines = (0..<50).map {
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"第 \#($0) 条"}]},"timestamp":"\#(now)"}"#
        }
        for index in [48, 49, 50] {
            lines.insert(#"{"type":"attachment","data":"\#(image)","timestamp":"\#(now)"}"#, at: index)
        }
        try write(lines, to: "-Users-me-myproj/sess.jsonl", under: claudeRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertEqual(s.transcript.map(\.text), (10..<50).map { "第 \($0) 条" })
    }

    // MARK: - 输出速率

    /// 同一条 message 按内容块拆成多行，中间还夹着流式执行的 tool_result：
    /// 起点必须是这条 message 之前的输入，而不是块之间的工具结果。
    func testClaudeOutputRateGroupsBlocksByMessageID() throws {
        let t0 = Date().addingTimeInterval(-100)
        func at(_ s: Double) -> String { Self.iso.string(from: t0.addingTimeInterval(s)) }
        try write([
            #"{"type":"user","message":{"content":"开始"},"timestamp":"\#(at(0))"}"#,
            #"{"type":"assistant","message":{"id":"m1","model":"claude-opus-5","stop_reason":"tool_use","usage":{"output_tokens":200},"content":[{"type":"thinking","thinking":""}]},"timestamp":"\#(at(4))"}"#,
            #"{"type":"assistant","message":{"id":"m1","model":"claude-opus-5","stop_reason":"tool_use","usage":{"output_tokens":200},"content":[{"type":"tool_use","name":"Read","input":{}}]},"timestamp":"\#(at(6))"}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]},"timestamp":"\#(at(7))"}"#,
            #"{"type":"assistant","message":{"id":"m1","model":"claude-opus-5","stop_reason":"tool_use","usage":{"output_tokens":200},"content":[{"type":"tool_use","name":"Read","input":{}}]},"timestamp":"\#(at(10))"}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]},"timestamp":"\#(at(12))"}"#,
            #"{"type":"assistant","message":{"id":"m2","model":"claude-opus-5","stop_reason":"end_turn","usage":{"output_tokens":100},"content":[{"type":"text","text":"完成"}]},"timestamp":"\#(at(22))"}"#,
            // 错误占位消息不是真实的模型输出
            #"{"type":"assistant","message":{"id":"m3","model":"<synthetic>","stop_reason":"stop_sequence","usage":{"output_tokens":0},"content":[{"type":"text","text":"API Error"}]},"timestamp":"\#(at(23))"}"#,
        ], to: "-Users-me-myproj/sess.jsonl", under: claudeRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        // (200 + 100) tokens / (10s + 10s)
        XCTAssertEqual(try XCTUnwrap(s.tokensPerSecond), 15, accuracy: 0.001)
    }

    /// 旧版 Claude Code 写的是流式中途的 usage，拿来算会严重偏低。
    func testClaudeOutputRateIgnoresUsageWithoutStopReason() throws {
        let t0 = Date().addingTimeInterval(-100)
        func at(_ s: Double) -> String { Self.iso.string(from: t0.addingTimeInterval(s)) }
        try write([
            #"{"type":"user","message":{"content":"开始"},"timestamp":"\#(at(0))"}"#,
            #"{"type":"assistant","message":{"id":"m1","model":"claude-opus-5","stop_reason":null,"usage":{"output_tokens":3},"content":[{"type":"text","text":"好"}]},"timestamp":"\#(at(20))"}"#,
        ], to: "-Users-me-myproj/sess.jsonl", under: claudeRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertNil(s.tokensPerSecond)
    }

    /// Codex 边流式输出边执行工具，工具结果可能在 token_usage_record 之前落盘。
    func testCodexOutputRateStartsBeforeTheResponsesFirstOutput() throws {
        let t0 = Date().addingTimeInterval(-100)
        func at(_ s: Double) -> String { Self.iso.string(from: t0.addingTimeInterval(s)) }
        try write([
            #"{"payload":{"id":"root-1","cwd":"/Users/me/myproj"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[]},"timestamp":"\#(at(0))"}"#,
            #"{"type":"response_item","payload":{"type":"reasoning"},"timestamp":"\#(at(5))"}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":""},"timestamp":"\#(at(6))"}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call_output"},"timestamp":"\#(at(7))"}"#,
            #"{"type":"token_usage_record","payload":{"usage":{"output_tokens":160}},"timestamp":"\#(at(8))"}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[]},"timestamp":"\#(at(10))"}"#,
            #"{"type":"token_usage_record","payload":{"usage":{"output_tokens":40}},"timestamp":"\#(at(12))"}"#,
        ], to: "rollout-2026-07-22T10-00-00-aaa.jsonl", under: codexRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        // (160 + 40) tokens / (8s + 5s)
        XCTAssertEqual(try XCTUnwrap(s.tokensPerSecond), 200.0 / 13, accuracy: 0.001)
    }

    func testTagShowsOutputRateOnlyWhenKnown() {
        let now = Date()
        var s = AgentSession(id: "/a", kind: .claude, title: "proj", snippet: "",
                             model: "opus-5", lastModified: now)
        XCTAssertEqual(AgentSessionsCard.tagText(s, now: now), "opus-5 · now")
        s.tokensPerSecond = 57.6
        XCTAssertEqual(AgentSessionsCard.tagText(s, now: now), "opus-5 · 58 tok/s · now")
    }

    /// 没有正文可读时不该给出一个展开后是空的箭头。
    func testSessionWithoutTranscriptIsNotExpandable() {
        let s = AgentSession(id: "/a", kind: .claude, title: "a", snippet: "摘要",
                             model: "", lastModified: Date())
        XCTAssertFalse(AgentSessionsCard.hasTranscript(s))
    }

    func testClaudeSubagentScan() throws {
        let now = Self.iso.string(from: Date())
        try write([
            #"{"type":"user","message":{"content":"主任务"},"timestamp":"\#(now)"}"#,
        ], to: "-Users-me-myproj/sess.jsonl", under: claudeRoot)
        try write([
            #"{"type":"user","message":{"content":"research the API"},"timestamp":"\#(now)"}"#,
        ], to: "-Users-me-myproj/sess/subagents/agent-1.jsonl", under: claudeRoot)

        let sessions = scanner().scan(live: [], claudeCwdCounts: ["-Users-me-myproj": 1])
        let s = try XCTUnwrap(sessions.first)
        XCTAssertTrue(s.isLive)
        XCTAssertEqual(s.children.count, 1)
        let child = try XCTUnwrap(s.children.first)
        XCTAssertEqual(child.nickname, "research the API")
        // 子代理共享父进程：存活继承
        XCTAssertTrue(child.isLive)
    }

    // MARK: - Codex 分组

    func testCodexGroupingByParentThread() throws {
        let now = Self.iso.string(from: Date())
        try write([
            #"{"payload":{"id":"root-1","cwd":"/Users/me/myproj"}}"#,
            #"{"payload":{"type":"user_message","message":"do stuff"},"timestamp":"\#(now)"}"#,
        ], to: "rollout-2026-07-22T10-00-00-aaa.jsonl", under: codexRoot)
        let childFile = try write([
            #"{"payload":{"id":"child-1","parent_thread_id":"root-1","cwd":"/Users/me/myproj","source":{"subagent":{"thread_spawn":{"agent_nickname":"researcher"}}}}}"#,
            #"{"payload":{"type":"user_message","message":"sub task"},"timestamp":"\#(now)"}"#,
        ], to: "rollout-2026-07-22T10-01-00-bbb.jsonl", under: codexRoot)

        // 只有子 rollout 的 fd 被持有：整个线程组仍应判活
        let sessions = scanner().scan(live: [try canonicalPath(childFile)], claudeCwdCounts: [:])
        XCTAssertEqual(sessions.count, 1)
        let root = try XCTUnwrap(sessions.first)
        XCTAssertEqual(root.threadID, "root-1")
        XCTAssertEqual(root.title, "myproj")
        XCTAssertEqual(root.projectDirectory, "/Users/me/myproj")
        XCTAssertTrue(root.isLive)
        XCTAssertEqual(root.children.count, 1)
        let child = try XCTUnwrap(root.children.first)
        XCTAssertEqual(child.nickname, "researcher")
        XCTAssertTrue(child.isLive)
    }

    // MARK: - 过期过滤

    func testSessionsOlderThanSixHoursDropped() throws {
        let old = Date().addingTimeInterval(-7 * 3600)
        let stamp = Self.iso.string(from: old)
        try write([
            #"{"type":"user","message":{"content":"旧会话"},"timestamp":"\#(stamp)"}"#,
        ], to: "-Users-me-oldproj/sess.jsonl", under: claudeRoot, mtime: old)
        try write([
            #"{"payload":{"id":"old-1","cwd":"/Users/me/oldproj"}}"#,
        ], to: "rollout-old.jsonl", under: codexRoot, mtime: old)

        XCTAssertTrue(scanner().scan(live: [], claudeCwdCounts: [:]).isEmpty)
        let cloudScanner = scanner()
        cloudScanner.recentInterval = ClusterSessionSnapshot.history
        XCTAssertEqual(cloudScanner.scan(live: [], claudeCwdCounts: [:]).count, 2)
    }

    // MARK: - 解析缓存

    /// 大小与 mtime 都没变的文件不重读；任一变化都重新解析。
    func testUnchangedTranscriptReusesParsedTail() throws {
        let mtime = Date().addingTimeInterval(-60)
        let rel = "-Users-me-myproj/sess.jsonl"
        try write([#"{"type":"user","message":{"content":"第一版"}}"#],
                  to: rel, under: claudeRoot, mtime: mtime)
        let s = scanner()
        XCTAssertEqual(s.scan(live: [], claudeCwdCounts: [:]).first?.prompt, "第一版")

        // 同样字节数、同样 mtime：命中缓存，仍是旧内容
        try write([#"{"type":"user","message":{"content":"第二版"}}"#],
                  to: rel, under: claudeRoot, mtime: mtime)
        XCTAssertEqual(s.scan(live: [], claudeCwdCounts: [:]).first?.prompt, "第一版")

        // 追加内容：大小变了，重新解析
        try write([#"{"type":"user","message":{"content":"第二版"}}"#,
                   #"{"type":"user","message":{"content":"第三版"}}"#],
                  to: rel, under: claudeRoot, mtime: mtime)
        XCTAssertEqual(s.scan(live: [], claudeCwdCounts: [:]).first?.prompt, "第三版")
    }

    // MARK: - busy/live 派生

    func testBusyLiveDerivation() {
        var s = AgentSession(id: "/t", kind: .claude, title: "t", snippet: "",
                             model: "", lastModified: Date())
        s.lastActivity = Date()
        XCTAssertFalse(s.isBusy, "未存活不可能 busy")

        s.isLive = true
        XCTAssertTrue(s.isBusy)

        s.lastActivity = Date().addingTimeInterval(-60)
        s = withModified(s, lastModified: Date().addingTimeInterval(-60))
        XCTAssertFalse(s.isBusy, "存活但 30 秒无活动是空闲")
        XCTAssertTrue(s.isLive)

        var child = AgentSession(id: "/c", kind: .claude, title: "c", snippet: "",
                                 model: "", lastModified: Date())
        child.isLive = true
        child.lastActivity = Date()
        var parent = AgentSession(id: "/p", kind: .claude, title: "p", snippet: "",
                                  model: "", lastModified: Date().addingTimeInterval(-3600))
        parent.children = [child]
        XCTAssertTrue(parent.anyLive)
        XCTAssertTrue(parent.anyBusy)
        XCTAssertFalse(parent.isBusy)
    }

    func testRecordedTurnStatusOverridesTheSilenceGuess() {
        var s = AgentSession(id: "/t", kind: .claude, title: "t", snippet: "",
                             model: "", lastModified: Date().addingTimeInterval(-300))
        s.isLive = true
        s.turn = .working
        XCTAssertTrue(s.isBusy, "长命令执行期间不写日志，仍在运行")

        s.lastActivity = Date()
        s.turn = .idle
        XCTAssertFalse(s.isBusy, "刚写完最后一条也已经停下")

        s.isLive = false
        s.turn = .working
        XCTAssertFalse(s.isBusy)
    }

    // MARK: - 本轮状态

    func testSessionsWaitingForTheUserComeFirst() {
        func session(_ id: String, _ turn: SessionTurn?, age: TimeInterval, live: Bool = true) -> AgentSession {
            var s = AgentSession(id: id, kind: .claude, title: id, snippet: "", model: "",
                                 lastModified: Date().addingTimeInterval(-age))
            s.isLive = live
            s.turn = turn
            return s
        }
        let waiting = session("waiting", .needsYou, age: 900)
        XCTAssertTrue(waiting.needsYou)
        XCTAssertFalse(waiting.isBusy)
        XCTAssertFalse(session("gone", .needsYou, age: 1, live: false).needsYou)

        let all = [session("working", .working, age: 1), session("idle", .idle, age: 5), waiting,
                   session("gone", .needsYou, age: 2, live: false)]
        XCTAssertEqual(all.sorted(by: AgentSession.listOrder).map(\.id), ["waiting", "working", "gone", "idle"])
        XCTAssertEqual(CompactPopoverView.compactSessions(from: all, limit: 2).map(\.id), ["waiting", "working"])
    }

    func testOnlySessionsWithAKnownProcessGetAPid() {
        func session(_ id: String, _ kind: AgentKind, live: Bool = true) -> AgentSession {
            var s = AgentSession(id: id, kind: kind, title: "", snippet: "", model: "", lastModified: Date())
            s.isLive = live
            return s
        }
        let snapshots = [
            ProcessDiscovery.Snapshot(kind: .claude, transcriptPath: nil, cwd: "/p", tty: "tty1",
                                      claudeRecord: ClaudeSessionRecord(sessionID: "a", turn: .idle), pid: 11),
            ProcessDiscovery.Snapshot(kind: .claude, transcriptPath: nil, cwd: "/p", tty: "tty2"),
            ProcessDiscovery.Snapshot(kind: .codex, transcriptPath: "/child.jsonl", cwd: "/p", pid: 22),
        ]
        func resolved(_ session: AgentSession) -> AgentSession {
            var session = session
            session.resolveProcess(from: snapshots)
            return session
        }
        XCTAssertEqual(resolved(session("/x/a.jsonl", .claude)).pid, 11)
        XCTAssertNil(resolved(session("/x/b.jsonl", .claude)).pid, "靠目录猜的会话不能跳转")
        XCTAssertNil(resolved(session("/x/a.jsonl", .claude, live: false)).pid)
        var parent = session("/parent.jsonl", .codex)
        parent.children = [session("/other.jsonl", .codex), session("/child.jsonl", .codex)]
        parent = resolved(parent)
        XCTAssertEqual([parent.pid] + parent.children.map(\.pid), [22, 22, 22], "一个 Codex 进程服务整个线程组")

        var split = session("/x/a.jsonl", .claude)
        split.children = [session("/child.jsonl", .codex), session("/other.jsonl", .codex)]
        split = resolved(split)
        XCTAssertEqual([split.pid] + split.children.map(\.pid), [11, 22, nil], "各自在不同终端打开时不互相覆盖")
    }

    func testSessionOpenInTwoTerminalsHasNoPid() {
        let path = "/.codex/sessions/log.jsonl"
        func pids(_ command: String, ttys: [String]) -> [pid_t?] {
            let ps = ttys.enumerated().map { "\($0.offset + 1) 0 \($0.element) \(command)" }.joined(separator: "\n")
            return ProcessDiscovery(claudeRecord: { _ in ClaudeSessionRecord(sessionID: "a", turn: .idle) })
                .snapshots(psOut: ps) { _ in ["1": "fcwd\nn/one\nn\(path)", "2": "fcwd\nn/one\nn\(path)"] }.map(\.pid)
        }
        for command in ["claude", "codex"] {
            XCTAssertEqual(pids(command, ttys: ["tty1", "tty2"]), [nil], command)
            XCTAssertEqual(pids(command, ttys: ["tty1", "tty1"]), [1], command)
        }
    }

    func testThreadHeldByTwoTerminalsDoesNotBorrowAnotherPid() {
        let a = "/.codex/sessions/a.jsonl", b = "/.codex/sessions/b.jsonl"
        let snapshots = ProcessDiscovery().snapshots(psOut: "1 0 tty1 codex\n2 0 tty2 codex\n3 0 tty3 codex") { _ in
            ["1": "fcwd\nn/one\nn\(a)", "2": "fcwd\nn/one\nn\(a)", "3": "fcwd\nn/one\nn\(b)"]
        }
        func session(_ id: String) -> AgentSession {
            var s = AgentSession(id: id, kind: .codex, title: "", snippet: "", model: "", lastModified: Date())
            s.isLive = true
            return s
        }
        var parent = session(a)
        parent.children = [session(b)]
        parent.resolveProcess(from: snapshots)
        XCTAssertNil(parent.pid)
        XCTAssertEqual(parent.children[0].pid, 3)
    }

    func testOlderTranscriptAlsoHeldElsewhereHasNoPid() {
        // rollout 文件名带时间戳，名称大的更新
        let old = "/.codex/sessions/rollout-1.jsonl", new = "/.codex/sessions/rollout-2.jsonl"
        let snapshots = ProcessDiscovery().snapshots(psOut: "1 0 tty1 codex\n2 0 tty2 codex") { _ in
            ["1": "fcwd\nn/one\nn\(old)\nn\(new)", "2": "fcwd\nn/one\nn\(old)"]
        }
        XCTAssertEqual(snapshots.map(\.transcriptPath), [new, old])
        XCTAssertEqual(snapshots.map(\.pid), [1, nil])
    }

    func testTranscriptHeldByAnUnregisteredTerminalHasNoPid() {
        let path = "/.claude/projects/p/a.jsonl"
        let snapshots = ProcessDiscovery(claudeRecord: { $0 == "1" ? ClaudeSessionRecord(sessionID: "a", turn: .idle) : nil })
            .snapshots(psOut: "1 0 tty1 claude\n2 0 tty2 claude") { _ in ["1": "fcwd\nn/one", "2": "fcwd\nn/one\nn\(path)"] }
        XCTAssertEqual(snapshots.map(\.pid), [nil, nil])
    }

    func testProcessEnvironmentLocatesTheHerdrPane() {
        var argc = Int32(2)
        var data = Data(bytes: &argc, count: 4)
        data.append(Data("/bin/claude\0\0\0\0claude\0HERDR_PANE_ID=argument\0HERDR_PANE_ID=w8:pA\0EMPTY=\0URL=a=b\0HERDR_SOCKET_PATH=/s\0\0junk=1\0".utf8))
        let environment = SessionTerminal.parseEnvironment(data)
        XCTAssertEqual(environment, ["HERDR_PANE_ID": "w8:pA", "EMPTY": "", "URL": "a=b", "HERDR_SOCKET_PATH": "/s"])
        XCTAssertEqual(SessionTerminal.HerdrPane(environment: environment)?.id, "w8:pA")
        XCTAssertEqual(SessionTerminal.paneID(of: "pane", in: #"{"id":"x","result":{"pane":{"pane_id":"w2:p2"}}}"#), "w2:p2")
        XCTAssertNil(SessionTerminal.paneID(of: "pane", in: #"{"error":{"code":"pane_not_found"}}"#))
        XCTAssertNil(SessionTerminal.HerdrPane(environment: ["HERDR_SOCKET_PATH": "/s"]))
        XCTAssertNil(SessionTerminal.HerdrPane(environment: ["HERDR_PANE_ID": "--help", "HERDR_SOCKET_PATH": "/s"]))
        XCTAssertEqual(SessionTerminal.parseEnvironment(Data()), [:])
        var renamed = Data(bytes: &argc, count: 4)
        renamed.append(Data("/bin/node\0\0x\0\0\0\0\0HERDR_PANE_ID=w8:pA\0\0".utf8))
        XCTAssertEqual(SessionTerminal.parseEnvironment(renamed), ["HERDR_PANE_ID": "w8:pA"], "进程改过标题")
    }

    func testHerdrClientsMatchTheSessionServer() {
        let ps = """
          10 ??      /Users/me/.local/bin/herdr server
          11 ttys001 herdr
          12 ttys002 /Users/me/.local/bin/herdr --session work
          13 ttys003 herdr --remote host
          14 ttys004 vim herdr
          15 ttys005 herdr session attach work
          16 ttys006 herdr --session=work
          17 ttys007 herdr --remote=host
          18 ttys008 herdr agent wait w1:p1
          19 ttys009 herdr
          20 ttys010 herdr session list
        """
        func clients(_ socket: String) -> [pid_t] {
            SessionTerminal.herdrClients(in: ps, socket: socket) { $0 == 19 ? ["HERDR_SESSION": "work"] : [:] }
        }
        XCTAssertEqual(clients("/c/herdr/herdr.sock"), [11])
        XCTAssertEqual(clients("/c/herdr/sessions/work/herdr.sock"), [12, 15, 16, 19])
        XCTAssertEqual(clients("/c/herdr/sessions/other/herdr.sock"), [])
    }

    func testSessionGroupFollowsTheMostUrgentMember() {
        func session(_ turn: SessionTurn?, live: Bool = true) -> AgentSession {
            var s = AgentSession(id: UUID().uuidString, kind: .claude, title: "", snippet: "", model: "",
                                 lastModified: Date().addingTimeInterval(-300))
            s.isLive = live
            s.turn = turn
            return s
        }
        XCTAssertEqual(session(.needsYou).group, .needsYou)
        XCTAssertEqual(session(.working).group, .working)
        XCTAssertEqual(session(.idle).group, .open)
        XCTAssertEqual(session(nil).group, .open)
        XCTAssertEqual(session(.working, live: false).group, .recent)
        var parent = session(.idle)
        parent.children = [session(.working)]
        XCTAssertEqual(parent.group, .working)
        parent.children.append(session(.needsYou))
        XCTAssertEqual(parent.group, .needsYou)
    }

    func testBridgeSummaryKeepsTheMostRecentSessionsWhenOneIsWaiting() {
        let sessions = (0..<4).map { i -> AgentSession in
            var s = AgentSession(id: "/\(i)", kind: .claude, title: "\(i)", snippet: "", model: "",
                                 lastModified: Date().addingTimeInterval(-Double(i) * 60))
            s.isLive = true
            s.turn = i == 3 ? .needsYou : .working
            return s
        }.sorted(by: AgentSession.listOrder)
        XCTAssertEqual(sessions.first?.title, "3")
        XCTAssertEqual(StatusService.sessionSummaries(sessions).map(\.project), ["0", "1", "2"])
    }

    func testWaitingSessionRaisesAndClearsProviderAttention() {
        let status = StatusService(usage: UsageFetcher())
        var s = AgentSession(id: "/s", kind: .claude, title: "p", snippet: "", model: "", lastModified: Date())
        s.isLive = true
        s.turn = .needsYou
        func current() -> BridgeSnapshot { status.applyingQuota(to: BridgeSnapshot()) }
        status.updateSessions([s])
        status.updateSessions([s])
        XCTAssertTrue(current().claude.needsInput)
        XCTAssertFalse(current().codex.needsInput)
        status.recordEvent(agent: "claude", event: "PermissionRequest", message: nil)
        XCTAssertEqual(current().recentEvents.map(\.kind), ["needs_input"], "同一次等待只记一次")
        status.recordEvent(agent: "claude", event: "PostToolUse", message: nil)

        s.turn = .working
        status.updateSessions([s])
        XCTAssertFalse(current().claude.needsInput, "批准后下一轮扫描就清除")
    }

    func testClaudeRegistryStatusMapping() throws {
        for (status, expected) in [("busy", .working), ("idle", .idle), ("waiting", .needsYou), ("future", nil)]
            as [(String, SessionTurn?)] {
            try write([#"{"pid":7,"sessionId":"abc","status":"\#(status)"}"#], to: "7.json", under: claudeRoot)
            let record = try XCTUnwrap(ClaudeSessionRecord.load(pid: "7", root: claudeRoot))
            XCTAssertEqual(record.sessionID, "abc")
            XCTAssertEqual(record.turn, expected, status)
        }
        XCTAssertNil(ClaudeSessionRecord.load(pid: "8", root: claudeRoot))
        try write(["not json"], to: "9.json", under: claudeRoot)
        XCTAssertNil(ClaudeSessionRecord.load(pid: "9", root: claudeRoot))
    }

    /// 同目录三个会话：两个进程有登记，一个没有。登记的按 ID 对上，剩下的才用 cwd 回退。
    func testClaudeRegistryMatchesSessionsInTheSameDirectory() throws {
        let old = Self.iso.string(from: Date().addingTimeInterval(-300))
        let line = #"{"type":"user","message":{"content":"hi"},"timestamp":"\#(old)"}"#
        for (name, age) in [("newest", 10.0), ("second", 100), ("running", 200), ("odd", 300), ("dead", 400)] {
            try write([line], to: "-Users-me-proj/\(name).jsonl", under: claudeRoot,
                      mtime: Date().addingTimeInterval(-age))
        }
        let records = ["1": ClaudeSessionRecord(sessionID: "running", turn: .working),
                       "2": ClaudeSessionRecord(sessionID: "newest", turn: .idle),
                       "3": ClaudeSessionRecord(sessionID: "odd", turn: nil)]
        // 5 是 1 所在终端的启动脚本，不能再算一个会话
        let ps = ((1...4).map { "\($0) 0 tty\($0) claude" } + ["5 0 tty1 zsh -c /Users/me/.local/bin/claude"])
            .joined(separator: "\n")
        let snapshots = ProcessDiscovery(claudeRecord: { records[$0] }).snapshots(psOut: ps) { pids in
            Dictionary(uniqueKeysWithValues: pids.map { ($0, "fcwd\nn/Users/me/proj") })
        }
        var tracker = LivenessTracker()
        func scan(_ snapshots: [ProcessDiscovery.Snapshot]) -> [String: AgentSession] {
            let tracked = tracker.update(snapshots: snapshots)
            let sessions = scanner().scan(live: tracked.live, claudeCwdCounts: tracked.claudeCwdCounts,
                                          claudeSessions: tracked.claudeSessions)
            return Dictionary(uniqueKeysWithValues: sessions.map {
                (URL(fileURLWithPath: $0.id).deletingPathExtension().lastPathComponent, $0)
            })
        }
        let sessions = scan(snapshots)
        XCTAssertEqual(Set(sessions.filter(\.value.isLive).keys), ["running", "newest", "odd", "second"])
        XCTAssertEqual(sessions["running"]?.isBusy, true)
        XCTAssertEqual(sessions["newest"]?.turn, .idle)
        XCTAssertNil(try XCTUnwrap(sessions["odd"]).turn)

        XCTAssertEqual(scan([])["running"]?.isBusy, true, "一次漏检仍在宽限期，状态沿用")
        XCTAssertEqual(scan([])["running"]?.isLive, false)
    }

    func testTailWindowCuttingAMultibyteCharacterKeepsTheSession() throws {
        for padding in 0..<3 {
            let filler = String(repeating: "a", count: padding) + String(repeating: "中", count: 50_000)
            try write([#"{"type":"assistant","message":{"content":"\#(filler)"}}"#,
                       #"{"type":"user","message":{"content":"继续"}}"#],
                      to: "-p/cut\(padding).jsonl", under: claudeRoot)
        }
        XCTAssertEqual(scanner().scan(live: [], claudeCwdCounts: [:]).map(\.prompt), ["继续", "继续", "继续"])
    }

    func testClaudeProcessGainingItsRegistryFileIsNotCountedTwice() {
        var tracker = LivenessTracker()
        let cwdOnly = ProcessDiscovery.Snapshot(kind: .claude, transcriptPath: nil, cwd: "/p", tty: "tty1")
        var registered = cwdOnly
        registered.claudeRecord = ClaudeSessionRecord(sessionID: "a", turn: .working)
        XCTAssertEqual(tracker.update(snapshots: [cwdOnly]).claudeCwdCounts, ["-p": 1])
        var result = tracker.update(snapshots: [registered])
        XCTAssertEqual(result.claudeCwdCounts, [:])
        XCTAssertEqual(result.claudeSessions, ["a": .working])
        result = tracker.update(snapshots: [cwdOnly])
        XCTAssertEqual(result.claudeCwdCounts, ["-p": 1])
        XCTAssertEqual(result.claudeSessions, [:])
    }

    func testCodexTurnStatusFollowsTheLastMarker() throws {
        func marker(_ type: String, at date: Date? = nil) -> String {
            let time = date.map { #""timestamp":"\#(Self.iso.string(from: $0))","# } ?? ""
            return #"{\#(time)"type":"event_msg","payload":{"type":"\#(type)"}}"#
        }
        let settings = marker("thread_settings_applied")
        let quoted = #"{"type":"response_item","payload":{"type":"message","content":"\"task_complete\""}}"#
        let filler = #"{"type":"response_item","payload":{"type":"message","content":"\#(String(repeating: "中", count: 50_000))"}}"#
        let cases: [(String, [String], TimeInterval, Bool?)] = [
            ("started", [marker("task_started"), quoted], 300, true),
            ("complete", [marker("task_started"), marker("task_complete"), settings], 1, false),
            ("aborted", [marker("task_started"), marker("turn_aborted")], 1, false),
            ("next", [marker("task_complete"), marker("task_started")], 300, true),
            ("long", [marker("task_started"), filler, settings], 300, true),
            ("long complete", [marker("task_complete"), filler], 300, false),
            ("long unknown", [settings, filler], 1, nil),
            ("resumed", [marker("task_started", at: Date().addingTimeInterval(-3600)),
                         marker("thread_settings_applied", at: Date())], 1, false),
            ("abandoned", [marker("task_started")], 31 * 60, false),
            ("unknown", [settings], 300, nil),
        ]
        for (name, lines, age, expected) in cases {
            let file = try write([#"{"payload":{"id":"\#(name)","cwd":"/p"}}"#] + lines,
                                 to: "rollout-\(name).jsonl", under: codexRoot,
                                 mtime: Date().addingTimeInterval(-age))
            let session = try XCTUnwrap(scanner().scan(live: [try canonicalPath(file)], claudeCwdCounts: [:])
                .first { $0.threadID == name })
            XCTAssertEqual(session.turn, expected.map { $0 ? .working : .idle }, name)
            XCTAssertEqual(session.isBusy, expected ?? (age < 30), name)
        }
    }

    private func withModified(_ s: AgentSession, lastModified: Date) -> AgentSession {
        var out = AgentSession(id: s.id, kind: s.kind, title: s.title, snippet: s.snippet,
                               model: s.model, lastModified: lastModified)
        out.isLive = s.isLive
        out.lastActivity = s.lastActivity
        return out
    }

    // MARK: - 存活跟踪

    func testLivenessTrackerRemovesAfterTwoMisses() {
        var tracker = LivenessTracker()
        let snap = ProcessDiscovery.Snapshot(kind: .codex, transcriptPath: "/a.jsonl", cwd: nil)

        XCTAssertTrue(tracker.update(snapshots: [snap]).live.contains("/a.jsonl"))
        // 第一次未见：宽限期内仍视为存活
        XCTAssertTrue(tracker.update(snapshots: []).live.contains("/a.jsonl"))
        // 连续第二次未见：移除
        XCTAssertFalse(tracker.update(snapshots: []).live.contains("/a.jsonl"))

        // 一次未见后重现：计数清零，仍存活
        _ = tracker.update(snapshots: [snap])
        _ = tracker.update(snapshots: [])
        XCTAssertTrue(tracker.update(snapshots: [snap]).live.contains("/a.jsonl"))
        XCTAssertTrue(tracker.update(snapshots: []).live.contains("/a.jsonl"))
    }

    func testLivenessTrackerClaudeCwdFallbackKeys() {
        var tracker = LivenessTracker()
        let snap = ProcessDiscovery.Snapshot(kind: .claude, transcriptPath: nil, cwd: "/Users/me/myproj")
        let result = tracker.update(snapshots: [snap, snap])
        XCTAssertTrue(result.live.isEmpty)
        XCTAssertEqual(result.claudeCwdCounts["-Users-me-myproj"], 2)
    }

    func testClaudeCwdFallbackMarksNewestTranscriptsLive() throws {
        let now = Self.iso.string(from: Date())
        let line = #"{"type":"user","message":{"content":"hi"},"timestamp":"\#(now)"}"#
        try write([line], to: "-Users-me-myproj/older.jsonl", under: claudeRoot,
                  mtime: Date().addingTimeInterval(-600))
        let newer = try write([line], to: "-Users-me-myproj/newer.jsonl", under: claudeRoot,
                              mtime: Date().addingTimeInterval(-10))

        let sessions = scanner().scan(live: [], claudeCwdCounts: ["-Users-me-myproj": 1])
        XCTAssertEqual(sessions.count, 2)
        let liveIDs = try sessions.filter(\.isLive).map { try canonicalPath(URL(fileURLWithPath: $0.id)) }
        XCTAssertEqual(liveIDs, [try canonicalPath(newer)])
    }

    func testClaudeCwdFallbackUsesClaudeProjectDirectoryEncoding() throws {
        let now = Self.iso.string(from: Date())
        try write([
            #"{"type":"user","message":{"content":"hi"},"timestamp":"\#(now)"}"#,
        ], to: "-Users-me-go-src-github-com-acme-my-api/sess.jsonl", under: claudeRoot)
        var tracker = LivenessTracker()
        let snapshot = ProcessDiscovery.Snapshot(
            kind: .claude, transcriptPath: nil,
            cwd: "/Users/me/go/src/github.com/acme/my_api")
        let tracked = tracker.update(snapshots: [snapshot])

        let session = try XCTUnwrap(scanner().scan(
            live: tracked.live,
            claudeCwdCounts: tracked.claudeCwdCounts
        ).first)
        XCTAssertTrue(session.isLive)
    }

    // MARK: - Gemini / Antigravity

    func testLivenessTrackerGeminiFallbackKeys() {
        var tracker = LivenessTracker()
        func cli(_ tty: String) -> ProcessDiscovery.Snapshot {
            ProcessDiscovery.Snapshot(kind: .gemini, transcriptPath: nil, cwd: "/Users/me/a#b", tty: tty)
        }
        let agy = ProcessDiscovery.Snapshot(kind: .gemini, transcriptPath: nil, cwd: "/x", antigravity: true)
        let result = tracker.update(snapshots: [cli("1"), cli("2"), agy, agy, agy])
        XCTAssertTrue(result.live.isEmpty)
        XCTAssertEqual(result.geminiCwdCounts, ["/Users/me/a#b": 2])
        XCTAssertEqual(result.antigravityCount, 3)
        XCTAssertTrue(result.claudeCwdCounts.isEmpty)
    }

    func testGeminiLivenessFollowsEachProcessMatch() {
        var tracker = LivenessTracker()
        let fallbackA = ProcessDiscovery.Snapshot(kind: .gemini, transcriptPath: nil, cwd: "/p", tty: "s001")
        let exactA = ProcessDiscovery.Snapshot(kind: .gemini, transcriptPath: "/s.json", cwd: "/p", tty: "s001")
        let fallbackB = ProcessDiscovery.Snapshot(kind: .gemini, transcriptPath: nil, cwd: "/p", tty: "s002")
        XCTAssertEqual(tracker.update(snapshots: [fallbackA]).geminiCwdCounts, ["/p": 1])
        // 同一进程打开了会话文件：只剩精确匹配，不再多占一个回退名额
        var result = tracker.update(snapshots: [exactA])
        XCTAssertEqual(result.live, ["/s.json"])
        XCTAssertTrue(result.geminiCwdCounts.isEmpty)
        // 反过来关掉会话文件：旧的精确匹配也不留
        result = tracker.update(snapshots: [fallbackA])
        XCTAssertTrue(result.live.isEmpty)
        XCTAssertEqual(result.geminiCwdCounts, ["/p": 1])
        // 同目录的另一个进程漏探一轮，仍按自己的宽限期保留
        _ = tracker.update(snapshots: [exactA, fallbackB])
        result = tracker.update(snapshots: [exactA])
        XCTAssertEqual(result.live, ["/s.json"])
        XCTAssertEqual(result.geminiCwdCounts, ["/p": 1])
        result = tracker.update(snapshots: [exactA])
        XCTAssertTrue(result.geminiCwdCounts.isEmpty)
    }

    func testGeminiCwdFallbackMatchesHashedAndNamedProjectDirectories() throws {
        let line = #"{"sessionId":"s","messages":[{"type":"user","content":"hi"}]}"#
        // 旧版：目录名是 cwd 的 sha256
        let hashed = "d2f01f8f40d3d60692694bafcc7b2ac97bf4dbec581bd35e9407df956fb4a1fa"
        try write([line], to: "\(hashed)/chats/session-old.json", under: geminiRoot,
                  mtime: Date().addingTimeInterval(-600))
        let hashedNewest = try write([line], to: "\(hashed)/chats/session-new.json", under: geminiRoot,
                                     mtime: Date().addingTimeInterval(-60))
        // 新版：projects.json 登记的短名
        try #"{"projects":{"/Users/me/named":"named"}}"#.write(
            to: geminiRoot.deletingLastPathComponent().appendingPathComponent("projects.json"),
            atomically: true, encoding: .utf8)
        let named = try write([line], to: "named/chats/session-1.json", under: geminiRoot,
                              mtime: Date().addingTimeInterval(-60))
        try write([line], to: "other/chats/session-1.json", under: geminiRoot,
                  mtime: Date().addingTimeInterval(-30))

        let sessions = scanner().scan(live: [], claudeCwdCounts: [:], geminiCwdCounts: [
            "/Users/chyiyaqing/chyi/github/elink-ai": 1,
            "/Users/me/named": 1,
        ])
        let liveIDs = try Set(sessions.filter(\.isLive).map { try canonicalPath(URL(fileURLWithPath: $0.id)) })
        XCTAssertEqual(liveIDs, [try canonicalPath(hashedNewest), try canonicalPath(named)])
    }

    func testExactlyLiveGeminiSessionDoesNotUseTheCwdFallbackSlot() throws {
        let line = #"{"sessionId":"s","messages":[{"type":"user","content":"hi"}]}"#
        let hashed = "d2f01f8f40d3d60692694bafcc7b2ac97bf4dbec581bd35e9407df956fb4a1fa"
        // 一个进程打开了最新会话，另一个进程只能按 cwd 匹配到次新的那个
        let older = try write([line], to: "\(hashed)/chats/session-older.json", under: geminiRoot,
                              mtime: Date().addingTimeInterval(-600))
        let newest = try write([line], to: "\(hashed)/chats/session-newest.json", under: geminiRoot,
                               mtime: Date().addingTimeInterval(-60))

        let sessions = scanner().scan(live: [try canonicalPath(newest)], claudeCwdCounts: [:], geminiCwdCounts: [
            "/Users/chyiyaqing/chyi/github/elink-ai": 1,
        ])
        let liveIDs = try Set(sessions.filter(\.isLive).map { try canonicalPath(URL(fileURLWithPath: $0.id)) })
        XCTAssertEqual(liveIDs, [try canonicalPath(newest), try canonicalPath(older)])
    }

    func testGeminiProcessMatchesOnlyTheExecutableOrNodeScript() {
        XCTAssertTrue(ProcessDiscovery.isGemini("gemini"))
        XCTAssertTrue(ProcessDiscovery.isGemini("/opt/homebrew/bin/gemini --resume"))
        XCTAssertTrue(ProcessDiscovery.isGemini("node /opt/homebrew/bin/gemini"))
        XCTAssertTrue(ProcessDiscovery.isGemini("node --inspect --max-old-space-size=4096 /opt/homebrew/bin/gemini"))
        XCTAssertTrue(ProcessDiscovery.isGemini("node --require node:fs /opt/homebrew/bin/gemini"))
        XCTAssertTrue(ProcessDiscovery.isGemini("node --diagnostic-dir /tmp /opt/homebrew/bin/gemini"))
        XCTAssertTrue(ProcessDiscovery.isGemini("node /x/@google/gemini-cli/bundle/gemini.js"))
        XCTAssertFalse(ProcessDiscovery.isGemini("vim gemini"))
        XCTAssertFalse(ProcessDiscovery.isGemini("grep -r gemini ."))
    }

    func testGeminiSnippetUnwrapsUserRequestAndKeepsMarkup() {
        XCTAssertEqual(SessionScanner.geminiSnippetText("<USER_REQUEST>\n修复问题\n</USER_REQUEST>\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>"),
                       "修复问题")
        XCTAssertEqual(SessionScanner.geminiSnippetText("<div>真实回复</div>"), "<div>真实回复</div>")
        XCTAssertNil(SessionScanner.geminiSnippetText("<USER_SETTINGS_CHANGE>mode</USER_SETTINGS_CHANGE>"))
        XCTAssertNil(SessionScanner.geminiSnippetText("<session_context>..."))
        XCTAssertNil(SessionScanner.geminiSnippetText("<hook_context>from SessionStart</hook_context>"))
        // 非交互模式的 SessionStart hook 前置在正文前：只剔除注入块，保留真实正文
        XCTAssertEqual(SessionScanner.geminiSnippetText("<hook_context>repo rules</hook_context>\n\n修复问题"), "修复问题")
        // USER_REQUEST 里的就是用户原话，以标签开头也原样保留
        XCTAssertEqual(SessionScanner.geminiSnippetText("<USER_REQUEST><hook_context>示例</hook_context> 请解释这段 XML</USER_REQUEST>"),
                       "<hook_context>示例</hook_context> 请解释这段 XML")
        // 正文中间提到的标签不是注入块
        XCTAssertEqual(SessionScanner.geminiSnippetText("请解释 `<hook_context>` 的用途"), "请解释 `<hook_context>` 的用途")
    }

    /// Gemini CLI 在 `content` 里展开了 @文件引用等内容时，会另存用户原话 `displayContent`，
    /// 原样显示（其中提到的标签也是用户原话）；BeforeAgent hook 追加的独立注入分段整段丢弃，
    /// 即使注入内容里又出现同名开标签。
    func testGeminiTranscriptPrefersDisplayContentAndDropsInjectedParts() throws {
        let ts = Self.iso.string(from: Date().addingTimeInterval(-30))
        let json = """
        {"sessionId":"s","messages":[
          {"id":"u1","type":"user","timestamp":"\(ts)",
           "content":[{"text":"看 @a.go"},{"text":"--- a.go ---\\npackage a"}],
           "displayContent":[{"text":"看 @a.go"}]},
          {"id":"u2","type":"user","timestamp":"\(ts)",
           "content":[{"text":"修复问题"},{"text":"<hook_context>请解释 <hook_context> 的用途</hook_context>"}]},
          {"id":"u3","type":"user","timestamp":"\(ts)",
           "content":[{"text":"x"}],
           "displayContent":"请检查这段 XML：<hook_context>示例</hook_context>"},
          {"id":"u4","type":"user","timestamp":"\(ts)",
           "content":[{"text":"x"}],
           "displayContent":[{"text":"<hook_context>示例</hook_context>"}]},
          {"id":"u5","type":"user","timestamp":"\(ts)",
           "content":[{"text":"<hook_context>规则</hook_context>\\n请解释这段 XML：<hook_context>示例</hook_context>"}]}
        ]}
        """
        try write([json], to: "proj/chats/session-d.json", under: geminiRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertEqual(s.transcript.map(\.text),
                       ["看 @a.go", "修复问题", "请检查这段 XML：<hook_context>示例</hook_context>",
                        "<hook_context>示例</hook_context>", "请解释这段 XML：<hook_context>示例</hook_context>"])
        XCTAssertEqual(s.snippet, "请解释这段 XML：<hook_context>示例</hook_context>")
    }

    func testConflictingProcessesKeepSessionLiveWithoutChoosingDirectory() {
        for (kind, path, command) in [(AgentKind.claude, "/.claude/projects/a/log.jsonl", "claude"),
                                      (.codex, "/.codex/sessions/log.jsonl", "codex"),
                                      (.gemini, "/.gemini/tmp/a/chats/session-a.json", "gemini")] {
            let ps = "1 0 tty1 \(command)\n2 0 tty1 \(command)"
            let snapshots = ProcessDiscovery().snapshots(psOut: ps) { _ in
                ["1": "fcwd\nn/one\nn\(path)", "2": "fcwd\nn/two\nn\(path)"]
            }
            var tracker = LivenessTracker()
            XCTAssertEqual(tracker.update(snapshots: snapshots).live, [path])
            var session = AgentSession(id: path, kind: kind, title: "", snippet: "", model: "", lastModified: Date())
            session.resolveDirectory(from: snapshots)
            XCTAssertNil(session.projectDirectory, command)
        }
    }

    func testOverlappingOpenFilesDoNotAssociateProcessDirectories() {
        for (kind, path, command) in [(AgentKind.claude, "/.claude/projects/a/", "claude"),
                                      (.codex, "/.codex/sessions/", "codex"),
                                      (.gemini, "/.gemini/tmp/a/chats/", "gemini")] {
            let a = path + "session-a.jsonl", b = path + "session-b.jsonl"
            let ps = "1 0 tty1 \(command)\n2 0 tty2 \(command)"
            let snapshots = ProcessDiscovery().snapshots(psOut: ps) { _ in
                ["1": "fcwd\nn/one\nn\(b)\nn\(a)", "2": "fcwd\nn/two\nn\(a)"]
            }
            var tracker = LivenessTracker()
            XCTAssertEqual(tracker.update(snapshots: snapshots).live, [a, b])
            for id in [a, b] {
                var session = AgentSession(id: id, kind: kind, title: "", snippet: "", model: "", lastModified: Date())
                session.resolveDirectory(from: snapshots)
                XCTAssertNil(session.projectDirectory, command)
            }
        }
    }

    func testProjectDirectoryRequiresUnambiguousTranscriptMatch() {
        var session = AgentSession(id: "/log", kind: .claude, title: "old", snippet: "", model: "", lastModified: Date())
        let a = ProcessDiscovery.Snapshot(kind: .claude, transcriptPath: "/log", cwd: "/one")
        let b = ProcessDiscovery.Snapshot(kind: .claude, transcriptPath: "/log", cwd: "/two")
        session.resolveDirectory(from: [a, b])
        XCTAssertNil(session.projectDirectory)
        session.resolveDirectory(from: [.init(kind: .claude, transcriptPath: nil, cwd: "/other"),
                                        .init(kind: .claude, transcriptPath: "/log", cwd: "relative")])
        XCTAssertNil(session.projectDirectory)
        session.resolveDirectory(from: [a])
        XCTAssertEqual(session.projectDirectory, "/one")
        session.resolveDirectory(from: [b])
        XCTAssertEqual(session.projectDirectory, "/one")
    }

    func testAntigravityProjectComesFromMatchingWorkspaceOnly() throws {
        func field(_ tag: UInt8, _ data: Data) -> Data { Data([tag, UInt8(data.count)]) + data }
        let uri = Data("file:///Users/me/My%20Project".utf8)
        let workspace = field(10, field(10, uri) + field(18, uri))
        XCTAssertNil(AntigravityWorkspace.directory(metadata: workspace.dropLast()))
        XCTAssertNil(AntigravityWorkspace.directory(metadata: workspace + workspace))
        XCTAssertNil(AntigravityWorkspace.directory(metadata: field(10, field(10, uri) + field(18, Data()))))
        let remote = Data("file://server/share".utf8)
        XCTAssertNil(AntigravityWorkspace.directory(metadata: field(10, field(10, remote) + field(18, remote))))
        for id in ["abc", "other"] {
            try write([#"{"type":"USER_INPUT","content":"Hello"}"#],
                      to: "\(id)/.system_generated/logs/transcript.jsonl", under: antigravityRoot)
        }
        let monitor = scanner()
        func scan() -> [AgentSession] { monitor.scan(live: [], claudeCwdCounts: [:], antigravityLive: 2) }
        XCTAssertTrue(scan().allSatisfy { $0.projectDirectory == nil })
        let dbFile = try write([], to: "conversations/abc.db", under: antigravityRoot.deletingLastPathComponent())
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbFile.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let hex = workspace.map { String(format: "%02x", $0) }.joined()
        let sql = "CREATE TABLE trajectory_metadata_blob(id TEXT, data BLOB);" +
            "INSERT INTO trajectory_metadata_blob VALUES('main', X'\(hex)')"
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let sessions = scan()
        let known = try XCTUnwrap(sessions.first { $0.threadID == "abc" })
        XCTAssertEqual(known.projectDirectory, "/Users/me/My Project")
        XCTAssertEqual(known.title, "My Project")
        XCTAssertEqual(known.agentName, "Antigravity")
        let other = try XCTUnwrap(sessions.first { $0.threadID == "other" })
        XCTAssertNil(other.projectDirectory)
        XCTAssertEqual(other.title, "Antigravity")
        try FileManager.default.moveItem(at: dbFile, to: dbFile.appendingPathExtension("old"))
        XCTAssertTrue(scan().allSatisfy { $0.projectDirectory == nil })
    }

    func testAntigravityPreviewSkipsGeneratedRecords() throws {
        try write([
            #"{"type":"USER_INPUT","content":"<USER_REQUEST>Review changes</USER_REQUEST>"}"#,
            #"{"type":"PLANNER_RESPONSE","content":"Done"}"#,
            #"{"type":"GENERIC","content":"Created At: 2026-12-18"}"#,
        ], to: "conv/.system_generated/logs/transcript.jsonl", under: antigravityRoot)
        let session = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertEqual(session.snippet, "Done")
        XCTAssertEqual(SessionSummaryRow.previewText(for: session), "Review changes")
    }

    func testAntigravityTranscriptTitleIDAndActivity() throws {
        let created = Date().addingTimeInterval(-90)
        let ts = ISO8601DateFormatter().string(from: created)
        let later = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-5))
        try write([
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"\#(ts)","content":"补充 gemini"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"\#(ts)","model":"gemini-4-neon","content":"已完成"}"#,
            #"{"step_index":2,"source":"SYSTEM","type":"SYSTEM_MESSAGE","created_at":"\#(later)","content":"<SYSTEM_MESSAGE>"}"#,
        ], to: "conv-1/.system_generated/logs/transcript.jsonl", under: antigravityRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertEqual(s.kind, .gemini)
        XCTAssertEqual(s.title, "Antigravity")
        XCTAssertEqual(s.threadID, "conv-1")
        XCTAssertEqual(s.model, "gemini-4-neon")
        XCTAssertEqual(s.snippet, "已完成")
        // 系统注入行不算活动；活动时间来自 created_at 而不是 mtime
        let activity = try XCTUnwrap(s.lastActivity)
        XCTAssertEqual(activity.timeIntervalSince1970, created.timeIntervalSince1970, accuracy: 1)
    }

    func testGeminiCLITranscriptRowsMakeSessionExpandable() throws {
        let ts = Self.iso.string(from: Date().addingTimeInterval(-30))
        let json = """
        {"sessionId":"s","messages":[
          {"id":"i","type":"info","timestamp":"\(ts)","content":"Installing IDE companion..."},
          {"id":"u","type":"user","timestamp":"\(ts)","content":[{"text":"code review"}]},
          {"id":"g","type":"gemini","timestamp":"\(ts)","model":"gemini-3-pro","content":"看一下 go.mod",
           "toolCalls":[{"id":"t","name":"read_file","args":{"file_path":"/repo/go.mod"},"resultDisplay":"module elink"},
                        {"id":"t2","name":"grep","args":{"pattern":"\\"exact phrase\\""}}]},
          {"id":"g2","type":"gemini","timestamp":"\(ts)","content":"<div>结果</div>"}
        ]}
        """
        try write([json], to: "proj/chats/session-x.json", under: geminiRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertTrue(AgentSessionsCard.hasTranscript(s))
        XCTAssertEqual(s.transcript.map(\.role), [.user, .assistant, .tool, .tool, .assistant])
        // Gemini CLI 的参数是原样字符串，自带的引号不能被当成 JSON 编码剥掉；
        // 以 `<div>` 开头的真实回复也要进展开区
        XCTAssertEqual(s.transcript.map(\.text),
                       ["code review", "看一下 go.mod", "go.mod", "\"exact phrase\"", "<div>结果</div>"])
        XCTAssertEqual(s.transcript[2].title, "read_file")
        XCTAssertEqual(s.transcript[2].id, "t")
        XCTAssertEqual(s.transcript[2].detail, "file_path: /repo/go.mod\n\nmodule elink")
        XCTAssertEqual(Set(s.transcript.map(\.id)).count, s.transcript.count)
    }

    func testAntigravityTranscriptRowsUnwrapRequestAndSkipSystemAndToolOutput() throws {
        let ts = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-30))
        try write([
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"\#(ts)","content":"<USER_REQUEST>\n/plan review MR\n</USER_REQUEST>\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"\#(ts)","content":"先看代码","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"ls -la\"","toolSummary":"\"List repo root\""}},{"name":"view_file","args":{"AbsolutePath":"\"/repo/main.go\""}}]}"#,
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","created_at":"\#(ts)","content":"total 8\ndrwxr-xr-x"}"#,
            #"{"step_index":3,"source":"SYSTEM","type":"SYSTEM_MESSAGE","created_at":"\#(ts)","content":"<SYSTEM_MESSAGE>"}"#,
        ], to: "conv-2/.system_generated/logs/transcript.jsonl", under: antigravityRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertEqual(s.transcript.map(\.role), [.user, .assistant, .tool, .tool])
        XCTAssertEqual(s.transcript.map(\.text), ["/plan review MR", "先看代码", "List repo root", "/repo/main.go"])
        XCTAssertEqual(s.transcript.map(\.title), ["", "", "run_command", "view_file"])
        XCTAssertEqual(s.transcript.suffix(2).map(\.id), ["step1.0", "step1.1"])
        XCTAssertEqual(s.transcript[2].detail, "ls -la\n\ntotal 8\ndrwxr-xr-x")
        XCTAssertEqual(s.transcript[3].detail, "AbsolutePath: /repo/main.go", "没有对应输出时只显示参数")
    }

    /// 列表按行尾显示的最近活动时间倒序，而不是文件 mtime：
    /// away_summary 之类的系统写入会刷新 mtime，却不是对话活动。
    func testSessionsSortByLastActivityNotFileMtime() throws {
        let stale = Self.iso.string(from: Date().addingTimeInterval(-3 * 86400))
        let fresh = Self.iso.string(from: Date().addingTimeInterval(-300))
        try write([#"{"type":"user","message":{"content":"旧会话"},"timestamp":"\#(stale)"}"#],
                  to: "-Users-me-a/old.jsonl", under: claudeRoot, mtime: Date().addingTimeInterval(-60))
        try write([#"{"type":"user","message":{"content":"新会话"},"timestamp":"\#(fresh)"}"#],
                  to: "-Users-me-b/new.jsonl", under: claudeRoot, mtime: Date().addingTimeInterval(-300))

        let sessions = scanner().scan(live: [], claudeCwdCounts: [:])
        XCTAssertEqual(sessions.map(\.prompt), ["新会话", "旧会话"])
    }

    /// 子任务刚有活动的父会话排在前面，行尾时间也要显示同一个时间，否则看起来没按时间排
    func testParentTagShowsNewestChildActivity() {
        UserDefaults.standard.set(AppLanguage.english.rawValue, forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.removeObject(forKey: AppLanguage.defaultsKey) }
        let now = Date()
        let child = AgentSession(id: "c", kind: .claude, title: "", snippet: "", model: "m",
                                 lastModified: now, lastActivity: now.addingTimeInterval(-60))
        let parent = AgentSession(id: "p", kind: .claude, title: "", snippet: "", model: "m",
                                  lastModified: now, children: [child],
                                  lastActivity: now.addingTimeInterval(-7200))
        XCTAssertEqual(AgentSessionsCard.tagText(parent, now: now), "m · 1m")
        XCTAssertEqual(AgentSessionsCard.subtitle(sessions: [parent], now: now), "1 session · last active 1m")
    }

    func testAntigravityProcessCountMarksNewestTranscriptsLive() throws {
        let line = #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","content":"hi"}"#
        try write([line], to: "old/.system_generated/logs/transcript.jsonl", under: antigravityRoot,
                  mtime: Date().addingTimeInterval(-600))
        let newest = try write([line], to: "new/.system_generated/logs/transcript.jsonl",
                               under: antigravityRoot, mtime: Date().addingTimeInterval(-10))

        let sessions = scanner().scan(live: [], claudeCwdCounts: [:], antigravityLive: 1)
        let liveIDs = try sessions.filter(\.isLive).map { try canonicalPath(URL(fileURLWithPath: $0.id)) }
        XCTAssertEqual(liveIDs, [try canonicalPath(newest)])
    }

    func testAntigravitySubagentsExtractsRoleTypeNameKillsAndIgnoresMalformedJSON() {
        let messages: [[String: Any]] = [
            [
                "step_index": 10,
                "type": "PLANNER_RESPONSE",
                "tool_calls": [
                    ["name": "read_file", "args": ["Path": "\"/repo/a.swift\""]],
                    ["name": "invoke_subagent", "args": ["Role": "\"Comment Auditor\"", "TypeName": "\"comment-sicko\""]],
                    ["name": "invoke_subagent", "args": ["Role": "\"   \"", "TypeName": "\"code-reviewer\""]],
                    ["name": "invoke_subagent", "args": ["Role": "Scout"]],
                ],
            ],
            [
                "step_index": 11,
                "type": "GENERIC",
                "content": "Created the following subagent:\n{\"conversationId\":\"hijacked-from-read-file\"}",
            ],
            [
                "step_index": 12,
                "type": "GENERIC",
                "content": """
                Created the following subagent:
                {
                  "conversationId": "sub-1",
                  "logAbsoluteUri": "file:///tmp/{nested}/transcript.jsonl",
                  "workspaceUris": ["file:///repo"]
                }
                trailing note
                """,
            ],
            [
                "step_index": 13,
                "type": "GENERIC",
                "content": "Created the following subagent:\n{\"conversationId\":\"sub-2\"}",
            ],
            [
                "step_index": 14,
                "type": "GENERIC",
                "content": "Created the following subagent:\n{\"conversationId\":\"sub-3\"}",
            ],
            [
                "step_index": 15,
                "type": "GENERIC",
                "content": "Created the following subagent:\n{not valid json",
            ],
            [
                "step_index": 16,
                "type": "GENERIC",
                "content": "Created the following subagent:\n{\"conversationId\": \"   \"}",
            ],
            [
                "step_index": 20,
                "type": "PLANNER_RESPONSE",
                "tool_calls": [
                    ["name": "manage_subagents", "args": [
                        "Action": "\"kill\"",
                        "ConversationIds": "[\"sub-2\"]",
                    ]],
                ],
            ],
            [
                "step_index": 21,
                "type": "GENERIC",
                "status": "DONE",
                "content": "Successfully killed 1 subagent(s)",
            ],
            [
                "step_index": 22,
                "type": "PLANNER_RESPONSE",
                "tool_calls": [
                    ["name": "manage_subagents", "args": ["Action": "kill_all"]],
                ],
            ],
            [
                "step_index": 23,
                "type": "GENERIC",
                "status": "ERROR",
                "content": "Failed to kill subagents",
            ],
        ]

        let partial = SessionScanner.antigravitySubagents(from: messages)
        XCTAssertEqual(partial, [
            "sub-1": AntigravitySubagentMeta(nickname: "Comment Auditor", killed: false),
            "sub-2": AntigravitySubagentMeta(nickname: "code-reviewer", killed: true),
            "sub-3": AntigravitySubagentMeta(nickname: "Scout", killed: false),
        ])

        let withKillAll = messages + [
            [
                "step_index": 25,
                "type": "PLANNER_RESPONSE",
                "tool_calls": [
                    ["name": "manage_subagents", "args": ["Action": "kill_all"]],
                ],
            ],
            [
                "step_index": 26,
                "type": "GENERIC",
                "status": "DONE",
                "content": "Successfully killed all subagents",
            ],
            [
                "step_index": 30,
                "type": "PLANNER_RESPONSE",
                "tool_calls": [
                    ["name": "invoke_subagent", "args": ["TypeName": "poteto-agent"]],
                ],
            ],
            [
                "step_index": 31,
                "type": "GENERIC",
                "content": "Created the following subagent:\n{\"conversationId\":\"sub-4\"}",
            ],
            [
                "step_index": NSNumber(value: Int.max),
                "type": "PLANNER_RESPONSE",
                "tool_calls": [
                    ["name": "invoke_subagent", "args": ["Role": "\"Overflow\""]],
                ],
            ],
        ]
        let afterKillAll = SessionScanner.antigravitySubagents(from: withKillAll)
        XCTAssertEqual(afterKillAll, [
            "sub-1": AntigravitySubagentMeta(nickname: "Comment Auditor", killed: true),
            "sub-2": AntigravitySubagentMeta(nickname: "code-reviewer", killed: true),
            "sub-3": AntigravitySubagentMeta(nickname: "Scout", killed: true),
            "sub-4": AntigravitySubagentMeta(nickname: "poteto-agent", killed: false),
        ])

        // Unindexed calls consume slots even on ERROR, and new turns clear stale unindexed calls.
        let unindexed: [[String: Any]] = [
            [
                "type": "PLANNER_RESPONSE",
                "tool_calls": [
                    ["name": "read_file", "args": ["Path": "\"/repo/a.swift\""]],
                ],
            ],
            [
                "type": "USER_INPUT",
                "content": "next turn",
            ],
            [
                "type": "PLANNER_RESPONSE",
                "tool_calls": [
                    ["name": "invoke_subagent", "args": ["Role": "\"First\""]],
                    ["name": "invoke_subagent", "args": ["Role": "\"Second\""]],
                ],
            ],
            [
                "type": "GENERIC",
                "status": "ERROR",
                "content": "Spawn failed",
            ],
            [
                "type": "GENERIC",
                "status": "RUNNING",
                "content": "Launching subagent...",
            ],
            [
                "type": "GENERIC",
                "status": "DONE",
                "content": "Created the following subagent:\n{\"conversationId\":\"unindexed-2\"}",
            ],
        ]
        XCTAssertEqual(SessionScanner.antigravitySubagents(from: unindexed), [
            "unindexed-2": AntigravitySubagentMeta(nickname: "Second", killed: false),
        ])

        // Intermediate RUNNING status must not consume step_index or apply premature kill_all.
        let withRunning: [[String: Any]] = [
            [
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "tool_calls": [
                    ["name": "invoke_subagent", "args": ["Role": "\"Runner\""]],
                ],
            ],
            [
                "step_index": 2,
                "type": "GENERIC",
                "status": "RUNNING",
                "content": "Starting...",
            ],
            [
                "step_index": 2,
                "type": "GENERIC",
                "status": "DONE",
                "content": "Created the following subagent:\n{\"conversationId\":\"run-1\"}",
            ],
            [
                "step_index": 5,
                "type": "PLANNER_RESPONSE",
                "tool_calls": [
                    ["name": "manage_subagents", "args": ["Action": "kill_all"]],
                ],
            ],
            [
                "step_index": 6,
                "type": "GENERIC",
                "status": "RUNNING",
                "content": "Killing...",
            ],
            [
                "step_index": 6,
                "type": "GENERIC",
                "status": "ERROR",
                "content": "Permission denied",
            ],
        ]
        XCTAssertEqual(SessionScanner.antigravitySubagents(from: withRunning), [
            "run-1": AntigravitySubagentMeta(nickname: "Runner", killed: false),
        ])
    }

    func testAntigravitySubagentsFoldIntoParentAndDoNotConsumeLiveSlots() throws {
        let now = Date()
        let ts = ISO8601DateFormatter().string(from: now)
        let rootALines = [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"\#(ts)","content":"Run checks"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"\#(ts)","tool_calls":[{"name":"invoke_subagent","args":{"Role":"\"Scout\"","TypeName":"\"general\""}},{"name":"invoke_subagent","args":{"Role":"\"Auditor\""}}]}"#,
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","created_at":"\#(ts)","content":"Created the following subagent:\n{\"conversationId\":\"child-live\"}"}"#,
            #"{"step_index":3,"source":"MODEL","type":"GENERIC","created_at":"\#(ts)","content":"Created the following subagent:\n{\"conversationId\":\"child-killed\"}"}"#,
            #"{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"\#(ts)","tool_calls":[{"name":"manage_subagents","args":{"Action":"\"kill\"","ConversationIds":"[\"child-killed\"]"}}]}"#,
            #"{"step_index":5,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"\#(ts)","content":"Successfully killed 1 subagent(s)"}"#,
        ]
        let simple = [#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"\#(ts)","content":"hi"}"#]

        // Subagents have newer mtime than parent root-a; root-b is older than root-a.
        let childLiveFile = try write(simple, to: "child-live/.system_generated/logs/transcript.jsonl",
                                      under: antigravityRoot, mtime: now.addingTimeInterval(-5))
        try write(simple, to: "child-killed/.system_generated/logs/transcript.jsonl",
                  under: antigravityRoot, mtime: now.addingTimeInterval(-10))
        try write(rootALines, to: "root-a/.system_generated/logs/transcript.jsonl",
                  under: antigravityRoot, mtime: now.addingTimeInterval(-20))
        try write(simple, to: "root-b/.system_generated/logs/transcript.jsonl",
                  under: antigravityRoot, mtime: now.addingTimeInterval(-60))
        try write(simple, to: "root-c/.system_generated/logs/transcript.jsonl",
                  under: antigravityRoot, mtime: now.addingTimeInterval(-120))

        let sessions = scanner().scan(live: [], claudeCwdCounts: [:], antigravityLive: 2)
        XCTAssertEqual(sessions.count, 3)
        let byThread = Dictionary(uniqueKeysWithValues: sessions.map { ($0.threadID, $0) })
        let rootA = try XCTUnwrap(byThread["root-a"])
        let rootB = try XCTUnwrap(byThread["root-b"])
        let rootC = try XCTUnwrap(byThread["root-c"])
        XCTAssertTrue(rootA.isLive)
        XCTAssertTrue(rootB.isLive, "Subagents must not steal antigravityLive slots from other roots")
        XCTAssertFalse(rootC.isLive)

        XCTAssertEqual(rootA.children.map(\.threadID), ["child-live", "child-killed"])
        XCTAssertEqual(rootA.children[0].nickname, "Scout")
        XCTAssertTrue(rootA.children[0].isLive)
        XCTAssertEqual(rootA.children[1].nickname, "Auditor")
        XCTAssertFalse(rootA.children[1].isLive, "Killed subagent must remain not live even when parent is live")

        // When only an unkilled child has an open fd, parent becomes live while killed sibling stays not live.
        let viaChildLive = scanner().scan(live: [try canonicalPath(childLiveFile)], claudeCwdCounts: [:], antigravityLive: 0)
        let rootAViaChild = try XCTUnwrap(viaChildLive.first { $0.threadID == "root-a" })
        XCTAssertTrue(rootAViaChild.isLive)
        XCTAssertEqual(rootAViaChild.children.map(\.isLive), [true, false])

        // Old root kept live via antigravityLive retains its old unkilled child even when
        // both children have newer mtime than the expired parent, while dropping the old killed child.
        let oldMtime = now.addingTimeInterval(-8 * 3600)
        try write(rootALines, to: "root-a/.system_generated/logs/transcript.jsonl",
                  under: antigravityRoot, mtime: oldMtime)
        try write(simple, to: "child-live/.system_generated/logs/transcript.jsonl",
                  under: antigravityRoot, mtime: oldMtime.addingTimeInterval(60))
        try write(simple, to: "child-killed/.system_generated/logs/transcript.jsonl",
                  under: antigravityRoot, mtime: oldMtime.addingTimeInterval(120))
        try write(simple, to: "root-b/.system_generated/logs/transcript.jsonl",
                  under: antigravityRoot, mtime: oldMtime.addingTimeInterval(-180))
        try write(simple, to: "root-c/.system_generated/logs/transcript.jsonl",
                  under: antigravityRoot, mtime: oldMtime.addingTimeInterval(-240))

        let oldLiveSessions = scanner().scan(live: [], claudeCwdCounts: [:], antigravityLive: 1)
        XCTAssertEqual(oldLiveSessions.map(\.threadID), ["root-a"])
        XCTAssertTrue(oldLiveSessions[0].isLive)
        XCTAssertEqual(oldLiveSessions[0].children.map(\.threadID), ["child-live"])
        XCTAssertTrue(oldLiveSessions[0].children[0].isLive)

        // When only an unkilled subagent has an open fd and its root is older than recentInterval
        // with antigravityLive == 0, the expired root must still be kept and revived.
        let oldChildRevivesRoot = scanner().scan(live: [try canonicalPath(childLiveFile)],
                                                 claudeCwdCounts: [:], antigravityLive: 0)
        XCTAssertEqual(oldChildRevivesRoot.map(\.threadID), ["root-a"])
        XCTAssertTrue(oldChildRevivesRoot[0].isLive)
        XCTAssertEqual(oldChildRevivesRoot[0].children.map(\.threadID), ["child-live"])
        XCTAssertTrue(oldChildRevivesRoot[0].children[0].isLive)
    }

    func testAntigravitySubagentsMultiLevelCyclesSelfRefAndOrphans() throws {
        let now = Date()
        let ts = ISO8601DateFormatter().string(from: now)
        func spawnLines(childID: String, role: String) -> [String] {
            [
                #"{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"\#(ts)","tool_calls":[{"name":"invoke_subagent","args":{"Role":"\"\#(role)\""}}]}"#,
                #"{"step_index":1,"source":"MODEL","type":"GENERIC","created_at":"\#(ts)","content":"Created the following subagent:\n{\"conversationId\":\"\#(childID)\"}"}"#,
            ]
        }
        let leafLines = [#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"\#(ts)","content":"work"}"#]

        // Multi-level: root -> mid -> leaf
        try write(spawnLines(childID: "mid", role: "Lead"),
                  to: "root/.system_generated/logs/transcript.jsonl", under: antigravityRoot,
                  mtime: now.addingTimeInterval(-30))
        try write(spawnLines(childID: "leaf", role: "Worker"),
                  to: "mid/.system_generated/logs/transcript.jsonl", under: antigravityRoot,
                  mtime: now.addingTimeInterval(-20))
        try write(leafLines, to: "leaf/.system_generated/logs/transcript.jsonl",
                  under: antigravityRoot, mtime: now.addingTimeInterval(-10))

        // Cycle: cyc-a <-> cyc-b
        try write(spawnLines(childID: "cyc-b", role: "B"),
                  to: "cyc-a/.system_generated/logs/transcript.jsonl", under: antigravityRoot,
                  mtime: now.addingTimeInterval(-40))
        try write(spawnLines(childID: "cyc-a", role: "A"),
                  to: "cyc-b/.system_generated/logs/transcript.jsonl", under: antigravityRoot,
                  mtime: now.addingTimeInterval(-50))

        // Self-reference: self-1 -> self-1
        try write(spawnLines(childID: "self-1", role: "Self"),
                  to: "self-1/.system_generated/logs/transcript.jsonl", under: antigravityRoot,
                  mtime: now.addingTimeInterval(-60))

        // Duplicate parent claim: newer parent wins
        try write(spawnLines(childID: "shared", role: "OldClaim"),
                  to: "claim-old/.system_generated/logs/transcript.jsonl", under: antigravityRoot,
                  mtime: now.addingTimeInterval(-80))
        try write(spawnLines(childID: "shared", role: "NewClaim"),
                  to: "claim-new/.system_generated/logs/transcript.jsonl", under: antigravityRoot,
                  mtime: now.addingTimeInterval(-70))
        try write(leafLines, to: "shared/.system_generated/logs/transcript.jsonl",
                  under: antigravityRoot, mtime: now.addingTimeInterval(-90))

        let sessions = scanner().scan(live: [], claudeCwdCounts: [:], antigravityLive: 0)
        let byThread = Dictionary(uniqueKeysWithValues: sessions.map { ($0.threadID, $0) })

        // Grandchild folds into root with children sorted by lastModified desc.
        let root = try XCTUnwrap(byThread["root"])
        XCTAssertEqual(root.children.map(\.threadID), ["leaf", "mid"])
        XCTAssertEqual(root.children.map(\.nickname), ["Worker", "Lead"])

        // Killing an intermediate subagent also keeps its descendant non-live when root is live.
        let killedTreeRoot = AgentSession(id: "/r", kind: .gemini, title: "Antigravity", snippet: "", model: "",
                                          lastModified: now, threadID: "r", isLive: true, isAntigravity: true)
        let killedMid = AgentSession(id: "/m", kind: .gemini, title: "Antigravity", snippet: "", model: "",
                                     lastModified: now, threadID: "m", parentID: "r", nickname: "Mid",
                                     isLive: true, isAntigravity: true)
        let descendantLeaf = AgentSession(id: "/l", kind: .gemini, title: "Antigravity", snippet: "", model: "",
                                          lastModified: now, threadID: "l", parentID: "m", nickname: "Leaf",
                                          isLive: true, isAntigravity: true)
        let groupedKilledTree = SessionScanner.groupAntigravity(
            [killedTreeRoot, killedMid, descendantLeaf],
            subagentMeta: [
                "m": AntigravitySubagentMeta(nickname: "Mid", killed: true),
                "l": AntigravitySubagentMeta(nickname: "Leaf", killed: false),
            ]
        )
        XCTAssertEqual(groupedKilledTree.first?.isLive, true)
        XCTAssertTrue(groupedKilledTree.first?.children.allSatisfy { !$0.isLive } == true)

        // Cycle does not hang or duplicate sessions.
        let cycleRoot = try XCTUnwrap(byThread["cyc-a"])
        XCTAssertNil(byThread["cyc-b"])
        XCTAssertEqual(cycleRoot.children.map(\.threadID), ["cyc-b"])

        // Self-reference ignored.
        let selfSess = try XCTUnwrap(byThread["self-1"])
        XCTAssertTrue(selfSess.children.isEmpty)
        XCTAssertNil(selfSess.nickname)

        // Newer parent wins duplicate claim.
        let claimNew = try XCTUnwrap(byThread["claim-new"])
        let claimOld = try XCTUnwrap(byThread["claim-old"])
        XCTAssertEqual(claimNew.children.map(\.threadID), ["shared"])
        XCTAssertEqual(claimNew.children.first?.nickname, "NewClaim")
        XCTAssertTrue(claimOld.children.isEmpty)

        // Orphan subagents stay standalone and keep their nicknames.
        let orphanA = AgentSession(id: "/a", kind: .gemini, title: "Antigravity", snippet: "", model: "",
                                   lastModified: now, threadID: "orphan-a", parentID: "missing",
                                   nickname: "Orphan A", isAntigravity: true)
        let orphanB = AgentSession(id: "/b", kind: .gemini, title: "Antigravity", snippet: "", model: "",
                                   lastModified: now.addingTimeInterval(-10), threadID: "orphan-b",
                                   parentID: "missing", nickname: "Orphan B", isAntigravity: true)
        let groupedOrphans = SessionScanner.groupAntigravity([orphanA, orphanB])
        XCTAssertEqual(groupedOrphans.map(\.threadID), ["orphan-a", "orphan-b"])
        XCTAssertEqual(groupedOrphans.map(\.nickname), ["Orphan A", "Orphan B"])
        XCTAssertTrue(groupedOrphans.allSatisfy { $0.children.isEmpty })

        // Deep acyclic chain (>10 hops) folds completely into its single root.
        var deepChain: [AgentSession] = [
            AgentSession(id: "/d0", kind: .gemini, title: "Antigravity", snippet: "", model: "",
                         lastModified: now, threadID: "d0", isLive: true, isAntigravity: true),
        ]
        for depth in 1...12 {
            deepChain.append(AgentSession(
                id: "/d\(depth)", kind: .gemini, title: "Antigravity", snippet: "", model: "",
                lastModified: now.addingTimeInterval(Double(-depth)), threadID: "d\(depth)",
                parentID: "d\(depth - 1)", nickname: "N\(depth)", isLive: false, isAntigravity: true
            ))
        }
        let groupedDeep = SessionScanner.groupAntigravity(deepChain)
        XCTAssertEqual(groupedDeep.count, 1)
        XCTAssertEqual(groupedDeep[0].threadID, "d0")
        XCTAssertEqual(groupedDeep[0].children.count, 12)
        XCTAssertTrue(groupedDeep[0].children.allSatisfy(\.isLive))

        // Duplicate root threadID without parentID must not turn one root into the other's child.
        let dupRootA = AgentSession(id: "/cli/dup", kind: .gemini, title: "Antigravity", snippet: "", model: "",
                                    lastModified: now, threadID: "dup", isLive: true, isAntigravity: true)
        let dupRootB = AgentSession(id: "/ide/dup", kind: .gemini, title: "Antigravity", snippet: "", model: "",
                                    lastModified: now.addingTimeInterval(-10), threadID: "dup", isLive: false,
                                    isAntigravity: true)
        let groupedDup = SessionScanner.groupAntigravity([dupRootA, dupRootB])
        XCTAssertEqual(groupedDup.count, 2)
        XCTAssertTrue(groupedDup.allSatisfy { $0.children.isEmpty })
    }

    func testGeminiJSONLReplayFollowsSetPatchAndRewind() throws {
        let ts = Self.iso.string(from: Date().addingTimeInterval(-30))
        func msg(_ id: String, _ type: String, _ content: String) -> String {
            #"{"id":"\#(id)","timestamp":"\#(ts)","type":"\#(type)","model":"gemini-3.5-pro","content":\#(content)}"#
        }
        try write([
            #"{"sessionId":"sess-1","projectHash":"h","startTime":"\#(ts)","kind":"main","directories":["/Users/me/proj"]}"#,
            #"{"$set":{"messages":[\#(msg("ctx", "user", #"[{"text":"<session_context>..."}]"#))]}}"#,
            msg("u1", "user", #"[{"text":"修复 "},{"text":"bug"}]"#),
            msg("g1", "gemini", #""草稿""#),
            #"{"$patch":{"id":"g1","content":"已修复"}}"#,
            msg("u2", "user", #""这条会被回退""#),
            #"{"$rewindTo":"u2"}"#,
        ], to: "proj/chats/session-1.jsonl", under: geminiRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        XCTAssertEqual(s.title, "proj")
        XCTAssertEqual(s.projectDirectory, "/Users/me/proj")
        XCTAssertEqual(s.threadID, "sess-1")
        XCTAssertEqual(s.model, "gemini-3.5-pro")
        XCTAssertEqual(s.snippet, "已修复")

        let (_, messages) = SessionScanner.replayGeminiLog([
            ["id": "a"], ["id": "b"], ["id": "c"],
            ["$patch": ["removeIds": ["b"], "orderIds": ["c", "a", "c"]]],
        ])
        XCTAssertEqual(messages.compactMap { $0["id"] as? String }, ["c", "a"])
    }

    func testGeminiCLIOutputRateCountsOutputAndThoughtsAcrossToolCalls() throws {
        let t0 = Date().addingTimeInterval(-100)
        func at(_ s: Double) -> String { Self.iso.string(from: t0.addingTimeInterval(s)) }
        let json = """
        {
          "sessionId": "sess-rate",
          "messages": [
            {"id":"u1","type":"user","timestamp":"\(at(0))","content":"code review"},
            {
              "id":"g1","type":"gemini","timestamp":"\(at(10))","model":"gemini-3-pro",
              "content":"checking files",
              "tokens":{"input":1000,"output":100,"thoughts":300,"cached":0,"tool":0,"total":1400},
              "toolCalls":[{"id":"t1","name":"read_file","timestamp":"\(at(12))"}]
            },
            {
              "id":"g2","type":"gemini","timestamp":"\(at(22))","model":"gemini-3-pro",
              "content":"done",
              "tokens":{"input":2000,"output":200,"thoughts":400,"cached":0,"tool":0,"total":2600}
            }
          ]
        }
        """
        try write([json], to: "proj/chats/session-rate.json", under: geminiRoot)

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        // (400 + 600) tokens / (10s + 10s) = 50 tok/s
        XCTAssertEqual(try XCTUnwrap(s.tokensPerSecond), 50, accuracy: 0.001)
        XCTAssertTrue(AgentSessionsCard.tagText(s, now: t0.addingTimeInterval(25)).contains("50 tok/s"))

        // 新用户消息缺少有效时间戳时必须清除上一轮起点，不能把跨轮空闲时间计入耗时
        let brokenTurn: [[String: Any]] = [
            ["type": "user", "timestamp": at(0)],
            ["type": "gemini", "timestamp": at(10), "tokens": ["output": 500]],
            ["type": "user"],
            ["type": "gemini", "timestamp": at(200), "tokens": ["output": 100]],
        ]
        XCTAssertEqual(try XCTUnwrap(SessionScanner.geminiOutputRate(brokenTurn, antigravity: false)),
                       50, accuracy: 0.001)
    }

    func testAntigravityOutputRatePairsPlannerWithNextModelStepAndFinalMtime() throws {
        let t0 = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 200)
        func at(_ s: Double) -> String { ISO8601DateFormatter().string(from: t0.addingTimeInterval(s)) }
        try write([
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"\#(at(0))","content":"hi"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(at(0))","model":"gemini-4-neon-medium","output_tokens":300}"#,
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","created_at":"\#(at(5))","content":"tool output"}"#,
            #"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(at(6))","model":"gemini-4-neon-medium","output_tokens":700}"#,
            // 后面隔了 120 秒才是用户输入：这段等待不能算进模型生成耗时
            #"{"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"\#(at(126))","content":"next"}"#,
            #"{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(at(126))","model":"gemini-4-neon-medium","output_tokens":500}"#,
            #"{"step_index":6,"source":"MODEL","type":"GENERIC","created_at":"\#(at(136))","content":"tool output 2"}"#,
            // 末尾纯文本回复：步骤完成时写入文件，以 mtime (at(143)) 作为结束时间
            #"{"step_index":7,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(at(138))","model":"gemini-4-neon-medium","output_tokens":400,"content":"done"}"#,
        ], to: "conv-rate/.system_generated/logs/transcript.jsonl", under: antigravityRoot,
           mtime: t0.addingTimeInterval(143))

        let s = try XCTUnwrap(scanner().scan(live: [], claudeCwdCounts: [:]).first)
        // (300 + 500 + 400) tokens / (5s + 10s + 5s) = 60 tok/s
        XCTAssertEqual(try XCTUnwrap(s.tokensPerSecond), 60.0, accuracy: 0.001)
    }

    func testAntigravityPureTextChatRetainsObservedRatesAcrossTurns() throws {
        let t0 = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 200)
        func at(_ s: Double) -> String { ISO8601DateFormatter().string(from: t0.addingTimeInterval(s)) }
        let path = "conv-chat/.system_generated/logs/transcript.jsonl"
        let scanner = scanner()

        // 第一轮纯文本回复完成：1000 tokens / 20s = 50 tok/s
        var lines = [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"\#(at(0))","content":"解释一下"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(at(0))","model":"gemini-4-neon-high","output_tokens":1000,"content":"回答"}"#,
        ]
        try write(lines, to: path, under: antigravityRoot, mtime: t0.addingTimeInterval(20))
        XCTAssertEqual(try XCTUnwrap(scanner.scan(live: [], claudeCwdCounts: [:]).first?.tokensPerSecond),
                       50.0, accuracy: 0.001)

        // 用户 100 秒后发出下一条问题，模型尚在生成中：第一轮已测得的速率不该消失
        lines.append(#"{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"\#(at(120))","content":"继续"}"#)
        try write(lines, to: path, under: antigravityRoot, mtime: t0.addingTimeInterval(120))
        XCTAssertEqual(try XCTUnwrap(scanner.scan(live: [], claudeCwdCounts: [:]).first?.tokensPerSecond),
                       50.0, accuracy: 0.001)

        // 第二轮纯文本回复完成：2000 tokens / 20s；两轮合并 (1000 + 2000) / (20 + 20) = 75 tok/s
        lines.append(#"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(at(120))","model":"gemini-4-neon-high","output_tokens":2000,"content":"继续回答"}"#)
        try write(lines, to: path, under: antigravityRoot, mtime: t0.addingTimeInterval(140))
        XCTAssertEqual(try XCTUnwrap(scanner.scan(live: [], claudeCwdCounts: [:]).first?.tokensPerSecond),
                       75.0, accuracy: 0.001)

        // 事后很久才被触碰的文件（mtime 晚于 created_at 超过 10 分钟）不应算出失真速率
        let staleStart = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        let staleMsgs: [[String: Any]] = [
            ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": staleStart, "output_tokens": 1000],
        ]
        XCTAssertNil(SessionScanner.geminiOutputRate(staleMsgs, antigravity: true, fileModified: Date()))
    }

    func testGeminiSessionReparsedOnlyWhenFileChanges() throws {
        let mtime = Date().addingTimeInterval(-60)
        try write([#"{"sessionId":"s","messages":[{"type":"gemini","content":"第一版"}]}"#],
                  to: "p/chats/session-1.json", under: geminiRoot, mtime: mtime)
        let s = scanner()
        XCTAssertEqual(s.scan(live: [], claudeCwdCounts: [:]).first?.snippet, "第一版")
        // 大小与 mtime 都不变：复用缓存
        try write([#"{"sessionId":"s","messages":[{"type":"gemini","content":"第二版"}]}"#],
                  to: "p/chats/session-1.json", under: geminiRoot, mtime: mtime)
        XCTAssertEqual(s.scan(live: [], claudeCwdCounts: [:]).first?.snippet, "第一版")
        try write([#"{"sessionId":"s","messages":[{"type":"gemini","content":"第三版内容"}]}"#],
                  to: "p/chats/session-1.json", under: geminiRoot)
        XCTAssertEqual(s.scan(live: [], claudeCwdCounts: [:]).first?.snippet, "第三版内容")
    }

    // MARK: - 设置开关

    func testAgentSessionsEnabledDefaultsOn() throws {
        let suite = "elink-agent-sessions-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(AgentSessionMonitor.enabled(in: defaults))
        AgentSessionMonitor.setEnabled(false, in: defaults)
        XCTAssertFalse(AgentSessionMonitor.enabled(in: defaults))
        AgentSessionMonitor.setEnabled(true, in: defaults)
        XCTAssertTrue(AgentSessionMonitor.enabled(in: defaults))
    }

    // MARK: - 相对时间

    /// 折叠的卡片上，徽章只说忙不忙。有几个会话、上次动静多久以前，要靠副标题。
    func testCollapsedSubtitleCountsSessionsAndTheLatestActivity() {
        UserDefaults.standard.set(AppLanguage.english.rawValue, forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.removeObject(forKey: AppLanguage.defaultsKey) }
        let now = Date()
        let old = AgentSession(id: "/a", kind: .claude, title: "a", snippet: "",
                               model: "", lastModified: now.addingTimeInterval(-7200))
        var recent = AgentSession(id: "/b", kind: .codex, title: "b", snippet: "",
                                  model: "", lastModified: now.addingTimeInterval(-3600))
        recent.lastActivity = now.addingTimeInterval(-300)

        XCTAssertEqual(AgentSessionsCard.subtitle(sessions: [old], now: now),
                       "1 session · last active 2h")
        // 取最近的那一个，而不是列表里的第一个
        XCTAssertEqual(AgentSessionsCard.subtitle(sessions: [old, recent], now: now),
                       "2 sessions · last active 5m")
        XCTAssertEqual(AgentSessionsCard.subtitle(sessions: [], now: now), "0 sessions")
    }

    func testRelativeTimeFormatting() {
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        UserDefaults.standard.set(AppLanguage.english.rawValue, forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }
        let now = Date()
        XCTAssertEqual(AgentSessionsCard.relativeTime(now.addingTimeInterval(-5), now: now), "now")
        XCTAssertEqual(AgentSessionsCard.relativeTime(now.addingTimeInterval(-300), now: now), "5m")
        XCTAssertEqual(AgentSessionsCard.relativeTime(now.addingTimeInterval(-7200), now: now), "2h")
        XCTAssertEqual(AgentSessionsCard.relativeTime(now.addingTimeInterval(-2 * 86_400), now: now), "2d")
    }

    // MARK: - 会话监控指标与步骤明细

    func testClaudeInspectionExtractsMetricsStepsAndAnomalies() throws {
        let t0 = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 300)
        func at(_ s: Double) -> String { Self.iso.string(from: t0.addingTimeInterval(s)) }
        try write([
            #"{"type":"user","message":{"content":"start"},"timestamp":"\#(at(0))"}"#,
            // 第 1 步：正常高缓存（90% cache hit, 100K context）
            #"{"type":"assistant","message":{"id":"m1","model":"claude-opus-5","stop_reason":"end_turn","usage":{"input_tokens":5000,"cache_creation_input_tokens":5000,"cache_read_input_tokens":90000,"output_tokens":500},"content":[{"type":"text","text":"ok"}]},"timestamp":"\#(at(5))"}"#,
            #"{"type":"user","message":{"content":"next"},"timestamp":"\#(at(10))"}"#,
            // 第 2 步：低缓存（20% < 50% 且 prompt >= 10K）+ 慢响应（35s >= 30s）
            #"{"type":"assistant","message":{"id":"m2","model":"claude-opus-5","stop_reason":"end_turn","usage":{"input_tokens":80000,"cache_creation_input_tokens":0,"cache_read_input_tokens":20000,"output_tokens":1000},"content":[{"type":"text","text":"slow"}]},"timestamp":"\#(at(45))"}"#,
            #"{"type":"user","message":{"content":"compact"},"timestamp":"\#(at(50))"}"#,
            // 第 3 步：上下文压缩（100K -> 40K，下降 60% 且 >= 10K）
            #"{"type":"assistant","message":{"id":"m3","model":"claude-opus-5","stop_reason":"end_turn","usage":{"input_tokens":4000,"cache_creation_input_tokens":0,"cache_read_input_tokens":36000,"output_tokens":400},"content":[{"type":"text","text":"compacted"}]},"timestamp":"\#(at(54))"}"#,
        ], to: "-Users-me-myproj/inspect.jsonl", under: claudeRoot)

        let s = scanner()
        let session = try XCTUnwrap(s.scan(live: [], claudeCwdCounts: [:], pricing: Pricing.builtIn).first)
        XCTAssertEqual(session.metrics.contextTokens, 40_000)
        // claude-opus-5 无显式 [1m] 标记时不猜测 200K/1M 上限，防止 >200K 误报 100%
        XCTAssertNil(session.metrics.contextWindow)
        XCTAssertNil(session.metrics.contextRatio)
        XCTAssertEqual(SessionScanner.modelContextWindow(for: "claude-opus-5-5[1m]"), 1_000_000)
        // cache_read = 90k + 20k + 36k = 146k; prompt = 100k + 100k + 40k = 240k
        XCTAssertEqual(try XCTUnwrap(session.metrics.cacheHitRate), 146.0 / 240.0, accuracy: 0.001)
        XCTAssertNotNil(session.metrics.sessionCost)
        XCTAssertNotNil(AgentSessionsCard.metricsSummaryText(session.metrics))

        // 尾部采样标记时，摘要显式标注为近期样本
        var partial = session.metrics
        partial.isPartialWindow = true
        let partialSummary = try XCTUnwrap(AgentSessionsCard.metricsSummaryText(partial))
        XCTAssertTrue(partialSummary.contains("recent") || partialSummary.contains("近期"))

        // 定价表变更时缓存必须失效并按新单价重新折算
        let doubledPrice: [String: ModelPricing] = [
            "claude-opus-5": ModelPricing(input: 10, output: 50, cacheRead: 1.0, cacheWrite: 12.5),
        ]
        let updated = try XCTUnwrap(s.scan(live: [], claudeCwdCounts: [:], pricing: doubledPrice).first)
        XCTAssertEqual(try XCTUnwrap(updated.metrics.sessionCost),
                       try XCTUnwrap(session.metrics.sessionCost) * 2.0, accuracy: 0.000_1)

        let inspection = s.inspect(session: session, pricing: Pricing.builtIn)
        XCTAssertEqual(inspection.totalStepCount, 3)
        // 倒序展示：最新第 3 步在最前
        XCTAssertEqual(inspection.steps.map(\.index), [3, 2, 1])
        XCTAssertEqual(inspection.steps[0].anomalies, [.compaction])
        XCTAssertEqual(Set(inspection.steps[1].anomalies), Set([.lowCache, .slowResponse]))
        XCTAssertTrue(inspection.steps[2].anomalies.isEmpty)
    }

    func testCodexInspectionDeduplicatesPairedRecordsAttributesFirstModelAndDoesNotShowStaleContext() throws {
        let t0 = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 200)
        func at(_ s: Double) -> String { Self.iso.string(from: t0.addingTimeInterval(s)) }
        // 同一调用先写 token_usage_record 再写 token_count，不能双计；
        // 模型声明前的开头用量应归属文件首个声明的模型（gpt-6-sol），即使后面切到 gpt-6-astra。
        try write([
            #"{"payload":{"id":"r1","cwd":"/Users/me/proj"}}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"hi"},"timestamp":"\#(at(0))"}"#,
            #"{"type":"response_item","payload":{"type":"reasoning"},"timestamp":"\#(at(2))"}"#,
            #"{"type":"token_usage_record","payload":{"usage":{"input_tokens":50000,"cached_input_tokens":40000,"output_tokens":1000,"reasoning_output_tokens":400}},"timestamp":"\#(at(10))"}"#,
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"model_context_window":258400,"total_token_usage":{"input_tokens":50000,"cached_input_tokens":40000,"output_tokens":1000,"reasoning_output_tokens":400,"total_tokens":51000},"last_token_usage":{"input_tokens":50000,"cached_input_tokens":40000,"output_tokens":1000,"reasoning_output_tokens":400,"total_tokens":51000}}},"timestamp":"\#(at(10))"}"#,
            #"{"type":"turn_context","payload":{"model":"gpt-6-sol"},"timestamp":"\#(at(11))"}"#,
            #"{"type":"turn_context","payload":{"model":"gpt-6-astra"},"timestamp":"\#(at(12))"}"#,
        ], to: "rollout-modern.jsonl", under: codexRoot)

        let s = scanner()
        let modern = try XCTUnwrap(s.scan(live: [], claudeCwdCounts: [:], pricing: Pricing.builtIn).first)
        XCTAssertEqual(modern.metrics.contextTokens, 50_000)
        XCTAssertEqual(modern.metrics.contextWindow, 258_400)
        XCTAssertEqual(try XCTUnwrap(modern.metrics.cacheHitRate), 0.8, accuracy: 0.001)

        let insp = s.inspect(session: modern, pricing: Pricing.builtIn)
        // 配对的 token_usage_record + token_count 合并为 1 步而非 2 步
        XCTAssertEqual(insp.steps.count, 1)
        XCTAssertEqual(insp.steps[0].model, "gpt-6-sol")
        XCTAssertEqual(insp.steps[0].reasoningTokens, 400)
        XCTAssertEqual(insp.steps[0].outputTokens, 600)
        XCTAssertEqual(try XCTUnwrap(insp.steps[0].durationSeconds), 10, accuracy: 0.01)

        // 若最新一步只有累计用量（缺 last_token_usage），汇总必须为 nil，不能回退显示上一步旧值
        let staleCtxFile = try write([
            #"{"payload":{"id":"r2","cwd":"/Users/me/proj","model":"gpt-6-sol"}}"#,
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":50000,"cached_input_tokens":0,"output_tokens":500,"reasoning_output_tokens":0,"total_tokens":50500},"last_token_usage":{"input_tokens":50000,"cached_input_tokens":0,"output_tokens":500,"reasoning_output_tokens":0,"total_tokens":50500}}},"timestamp":"\#(at(5))"}"#,
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":120000,"cached_input_tokens":0,"output_tokens":1000,"reasoning_output_tokens":0,"total_tokens":121000}}},"timestamp":"\#(at(15))"}"#,
        ], to: "rollout-stale-ctx.jsonl", under: codexRoot)
        let staleInsp = SessionScanner.inspectFile(staleCtxFile, kind: .codex, fallbackModel: "gpt-6-sol",
                                                   pricing: Pricing.builtIn)
        XCTAssertEqual(staleInsp.steps.count, 2)
        XCTAssertNil(staleInsp.steps[0].contextTokens)
        XCTAssertNil(staleInsp.metrics.contextTokens)

        // 尾部采样（isPartialTail = true）的首条仅含 total_token_usage 时只能作基线、不计入近期步骤
        let tailLines: [Substring] = [
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":500000,"cached_input_tokens":0,"output_tokens":10000,"reasoning_output_tokens":0,"total_tokens":510000}}},"timestamp":"\#(at(5))"}"#,
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":510000,"cached_input_tokens":5000,"output_tokens":10500,"reasoning_output_tokens":0,"total_tokens":520500}}},"timestamp":"\#(at(10))"}"#,
        ]
        let tailParsed = SessionScanner.parseCodexSteps(tailLines, pricing: Pricing.builtIn,
                                                        fallbackModel: "gpt-6-sol", isPartialTail: true)
        XCTAssertEqual(tailParsed.steps.count, 1)
        XCTAssertEqual(tailParsed.steps[0].totalTokens, 10_500)

        // 只提供 total_tokens、缺少分类字段的 Codex 日志必须保留步骤与总量
        let totalOnlyLines: [Substring] = [
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":12345},"last_token_usage":{"total_tokens":12345}}},"timestamp":"\#(at(5))"}"#,
        ]
        let totalOnlyParsed = SessionScanner.parseCodexSteps(totalOnlyLines, pricing: Pricing.builtIn,
                                                             fallbackModel: "gpt-6-sol")
        XCTAssertEqual(totalOnlyParsed.steps.count, 1)
        XCTAssertEqual(totalOnlyParsed.steps[0].totalTokens, 12_345)
        XCTAssertNil(totalOnlyParsed.steps[0].cost)

        // 先写带分类的 token_usage_record、再写仅含 total_tokens 的 token_count：合并时保留已有分类字段
        let mixedPairLines: [Substring] = [
            #"{"type":"turn_context","payload":{"model":"gpt-6-sol"},"timestamp":"\#(at(0))"}"#,
            #"{"type":"token_usage_record","payload":{"usage":{"input_tokens":50000,"cached_input_tokens":40000,"output_tokens":1000,"reasoning_output_tokens":400}},"timestamp":"\#(at(5))"}"#,
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":51000},"last_token_usage":{"total_tokens":51000}}},"timestamp":"\#(at(5))"}"#,
        ]
        let mixedPair = SessionScanner.parseCodexSteps(mixedPairLines, pricing: Pricing.builtIn,
                                                       fallbackModel: "gpt-6-sol")
        XCTAssertEqual(mixedPair.steps.count, 1)
        XCTAssertEqual(mixedPair.steps[0].cacheReadTokens, 40_000)
        XCTAssertEqual(mixedPair.steps[0].outputTokens, 600)
        XCTAssertNotNil(mixedPair.steps[0].cost)

        // 尾部采样中，首条模型声明前的步骤不归给后续切出的新模型
        let tailSwitchLines: [Substring] = [
            #"{"type":"token_usage_record","payload":{"usage":{"input_tokens":10000,"cached_input_tokens":0,"output_tokens":500,"reasoning_output_tokens":0}},"timestamp":"\#(at(1))"}"#,
            #"{"type":"turn_context","payload":{"model":"gpt-6-astra"},"timestamp":"\#(at(2))"}"#,
        ]
        let tailSwitched = SessionScanner.parseCodexSteps(tailSwitchLines, pricing: Pricing.builtIn,
                                                          fallbackModel: "gpt-6-astra", isPartialTail: true)
        XCTAssertEqual(tailSwitched.steps.first?.model, "")
        XCTAssertTrue(tailSwitched.unpriced.contains("unknown"))
    }

    func testGeminiInspectionRetainsRewoundCallsUsageAndUsesActiveBranchContext() throws {
        let t0 = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 100)
        func at(_ s: Double) -> String { Self.iso.string(from: t0.addingTimeInterval(s)) }
        let file = try write([
            #"{"sessionId":"sess-rw","projectHash":"h","startTime":"\#(at(0))","kind":"main"}"#,
            #"{"id":"u1","timestamp":"\#(at(0))","type":"user","content":"first"}"#,
            #"{"id":"g1","timestamp":"\#(at(5))","type":"gemini","model":"gemini-3-pro-preview","content":"draft","tokens":{"input":10000,"cached":8000,"output":200,"thoughts":100,"tool":0,"total":10300}}"#,
            // 同 ID 后续替换若缺少 tokens，不能抹掉已消耗用量
            #"{"$set":{"messages":[{"id":"u1","timestamp":"\#(at(0))","type":"user","content":"first"},{"id":"g1","timestamp":"\#(at(5))","type":"gemini","content":"draft edited"}]}}"#,
            #"{"id":"u2","timestamp":"\#(at(10))","type":"user","content":"second"}"#,
            // 缺少 model 字段的调用应计入 unknown 未定价提示
            #"{"id":"g2","timestamp":"\#(at(15))","type":"gemini","content":"rewound","tokens":{"input":20000,"cached":15000,"output":300,"thoughts":100,"tool":0,"total":20400}}"#,
            #"{"$rewindTo":"u2"}"#,
        ], to: "proj/chats/session-rewind.jsonl", under: geminiRoot)

        let insp = SessionScanner.inspectFile(file, kind: .gemini, pricing: Pricing.builtIn)
        // g1 保留旧用量、g2 虽被回退也保留用量与成本；但当前上下文来自重放后的活跃分支（g1 替换后无 tokens -> nil，或看未替换的 g1）
        XCTAssertEqual(insp.totalStepCount, 2)
        XCTAssertEqual(insp.steps.count, 2)
        XCTAssertGreaterThan(try XCTUnwrap(insp.metrics.sessionCost), 0)
        XCTAssertTrue(insp.unpricedModels.contains("unknown"))

        // Gemini 上下文上限：仅对已知系列返回，未知变体返回 nil
        XCTAssertEqual(SessionScanner.modelContextWindow(for: "gemini-1.5-pro"), 2_000_000)
        XCTAssertEqual(SessionScanner.modelContextWindow(for: "gemini-4-neon-medium"), 1_000_000)
        XCTAssertNil(SessionScanner.modelContextWindow(for: "gemini-experimental-unknown"))

        // 回退到不同模型分支（gemini-1.5-pro 2M）后，上下文上限取活跃分支模型而非历史步骤（gemini-3-pro 1M）
        let branchFile = try write([
            #"{"sessionId":"sess-branch","projectHash":"h","startTime":"\#(at(0))","kind":"main"}"#,
            #"{"id":"u1","timestamp":"\#(at(0))","type":"user","content":"first"}"#,
            #"{"id":"g1","timestamp":"\#(at(5))","type":"gemini","model":"gemini-1.5-pro","content":"a","tokens":{"input":800000,"cached":0,"output":100,"thoughts":0,"tool":0,"total":800100}}"#,
            #"{"id":"u2","timestamp":"\#(at(10))","type":"user","content":"second"}"#,
            #"{"id":"g2","timestamp":"\#(at(15))","type":"gemini","model":"gemini-3-pro-preview","content":"b","tokens":{"input":100000,"cached":0,"output":100,"thoughts":0,"tool":0,"total":100100}}"#,
            #"{"$rewindTo":"u2"}"#,
        ], to: "proj/chats/session-branch.jsonl", under: geminiRoot)
        let branchInsp = SessionScanner.inspectFile(branchFile, kind: .gemini, pricing: Pricing.builtIn)
        XCTAssertEqual(branchInsp.metrics.contextTokens, 800_000)
        XCTAssertEqual(branchInsp.metrics.contextWindow, 2_000_000)
        XCTAssertEqual(try XCTUnwrap(branchInsp.metrics.contextRatio), 0.4, accuracy: 0.001)
        // 含未定价模型时列表摘要金额带 "+" 标明为部分估算
        XCTAssertTrue(branchInsp.metrics.hasUnpricedModels)
        XCTAssertTrue(try XCTUnwrap(AgentSessionsCard.metricsSummaryText(branchInsp.metrics)).contains("+"))

        // Antigravity 同 step_index 重复写入 DONE 记录应去重保留最后一份，且 id 唯一
        let dupAgy = SessionScanner.parseGeminiSteps([
            ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "model": "gemini-4-neon-medium",
             "input_tokens": 1000, "cache_read_tokens": 2000, "output_tokens": 100],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "model": "gemini-4-neon-medium",
             "input_tokens": 1000, "cache_read_tokens": 4000, "output_tokens": 200],
        ], antigravity: true, pricing: Pricing.builtIn)
        XCTAssertEqual(dupAgy.steps.count, 1)
        XCTAssertEqual(dupAgy.steps[0].cacheReadTokens, 4_000)
        XCTAssertEqual(dupAgy.steps[0].outputTokens, 200)
    }

    func testGeminiAndAntigravityInspectionAndUnknownWindowFallback() throws {
        let t0 = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 200)
        func at(_ s: Double) -> String { ISO8601DateFormatter().string(from: t0.addingTimeInterval(s)) }
        try write([
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"\#(at(0))","content":"hi"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(at(0))","model":"gemini-4-neon-medium","input_tokens":20000,"cache_read_tokens":80000,"output_tokens":500}"#,
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","created_at":"\#(at(10))","content":"ok"}"#,
        ], to: "conv-insp/.system_generated/logs/transcript.jsonl", under: antigravityRoot,
           mtime: t0.addingTimeInterval(10))

        let s = scanner()
        let agy = try XCTUnwrap(s.scan(live: [], claudeCwdCounts: [:], pricing: Pricing.builtIn).first)
        XCTAssertEqual(agy.metrics.contextTokens, 100_000)
        XCTAssertEqual(agy.metrics.contextWindow, 1_000_000)
        XCTAssertEqual(try XCTUnwrap(agy.metrics.cacheHitRate), 0.8, accuracy: 0.001)
        XCTAssertNotNil(agy.metrics.sessionCost)

        // 未知模型不猜测上下文上限，UI 展示绝对 token 数而不是假百分比
        XCTAssertNil(SessionScanner.modelContextWindow(for: "custom-mystery-model"))
        let unknownMetrics = SessionMetrics(contextTokens: 142_000, contextWindow: nil,
                                            cacheHitRate: nil, sessionCost: nil, totalTokens: 142_000)
        XCTAssertEqual(SessionDetailView.contextValueText(unknownMetrics), "\(UsageFormat.tokens(142_000)) ctx")
    }

    func testInspectionCapsStepsToLatestEightyAndReusesCache() throws {
        let t0 = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 200)
        let ts = Self.iso.string(from: t0)
        let lines = (1...100).map { i in
            #"{"type":"assistant","message":{"id":"m\#(i)","model":"claude-opus-5","stop_reason":"end_turn","usage":{"input_tokens":1000,"cache_read_input_tokens":4000,"output_tokens":100},"content":[{"type":"text","text":"ok"}]},"timestamp":"\#(ts)"}"#
        }
        let mtime = t0.addingTimeInterval(10)
        let file = try write(lines, to: "-Users-me-big/sess.jsonl", under: claudeRoot, mtime: mtime)
        let sess = AgentSession(id: file.path, kind: .claude, title: "big", snippet: "",
                                model: "opus-5", lastModified: mtime)
        let s = scanner()
        let first = s.inspect(session: sess, pricing: Pricing.builtIn)
        XCTAssertEqual(first.totalStepCount, 100)
        XCTAssertEqual(first.steps.count, SessionScanner.maxInspectionSteps)
        XCTAssertEqual(first.steps.first?.index, 100)
        XCTAssertEqual(first.steps.last?.index, 21)

        // 相同 size 与 mtime 命中缓存
        let second = s.inspect(session: sess, pricing: Pricing.builtIn)
        XCTAssertEqual(second, first)
    }

    // MARK: - 子进程超时

    private func liveThreadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return -1 }
        for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                      vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        return Int(count)
    }

    /// 忽略 SIGTERM 的单进程，对应 lsof 卡在内核态时 `terminate()` 无效的真实故障。
    /// 用 sleep 复现不出问题：它会乖乖响应 SIGTERM，掩盖掉这里要守住的不变量。
    private static let stubbornChild = ["-e", #"$SIG{TERM} = "IGNORE"; sleep 30"#]

    func testRunTimesOutPromptlyEvenWhenChildIgnoresSIGTERM() {
        let start = Date()
        XCTAssertNil(ProcessDiscovery().run("/usr/bin/perl", Self.stubbornChild, timeout: 0.2))
        // 只有 SIGKILL 能让管道立刻 EOF；靠 SIGTERM 会一路拖满 30 秒
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    /// 每次超时漏掉一个全局池线程时，漏满 64 个软上限后整个 app 都会饿死。
    func testRepeatedTimeoutsDoNotLeakThreads() {
        let discovery = ProcessDiscovery()
        for _ in 0..<3 { _ = discovery.run("/usr/bin/perl", Self.stubbornChild, timeout: 0.05) }
        let baseline = liveThreadCount()

        for _ in 0..<70 { _ = discovery.run("/usr/bin/perl", Self.stubbornChild, timeout: 0.05) }

        XCTAssertLessThan(liveThreadCount() - baseline, 16)
        // 池子仍然健康的最终判据：超时之后普通命令依旧跑得通
        XCTAssertEqual(discovery.run("/bin/echo", ["ok"], timeout: 5)?
            .trimmingCharacters(in: .whitespacesAndNewlines), "ok")
    }
}
