import XCTest
@testable import ElinkAIBridge

/// 正在运行的 Grok 会话。样本全部合成，目录结构与 Grok 2 相同。
final class GrokSessionTests: XCTestCase {
    private var home: URL!
    private let id = "11111111-2222-3333-4444-555555555555"
    private var transcript: URL {
        home.appendingPathComponent("agent-host/projects/Users-me-app/agent-transcripts/\(id)/\(id).jsonl")
    }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("elink-grok-\(UUID().uuidString)").resolvingSymlinksInPath()
        try write([
            line("user", "<user_info>\nmacOS\n</user_info>"),
            line("user", "<timestamp>Monday, Dec 28, 2026, 9:00 AM (UTC+8)</timestamp>\n<user_query>\n修好登录\n</user_query>"),
            #"{"role":"assistant","message":{"content":[{"type":"text","text":"我先看代码"},{"type":"tool_use","id":"t1","name":"Shell","input":{"command":"ls","description":"列出文件"}}]}}"#,
            line("assistant", "已经修好"),
        ], to: transcript)
        try write([#"{"title":"登录","workspacePaths":["/Users/me/app"]}"#], to: session("meta.json"))
        try write(["grok-4.7"], to: session("grok-session-model"))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    private func session(_ name: String) -> URL { home.appendingPathComponent("agent-host/sessions/\(id)/\(name)") }

    private func line(_ role: String, _ text: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["role": role, "message": ["content": [["type": "text", "text": text]]]])
        return String(decoding: data, as: UTF8.self)
    }

    private func write(_ lines: [String], to file: URL, age: TimeInterval = 0) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        try setAge(age, of: file)
    }

    private func setAge(_ age: TimeInterval, of file: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: file.path)
    }

    private func endTurn(secondsAgo: TimeInterval) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ended = formatter.string(from: Date().addingTimeInterval(-secondsAgo))
        try write([#"{"session":{"inputTokens":900,"cachedReadTokens":600,"outputTokens":100,"totalTokens":1000},"turns":[{"endedAt":"2026-01-01T00:00:00Z"},{"endedAt":"\#(ended)"}]}"#],
                  to: session("usage.json"))
    }

    private func scan(live: Bool = true) -> [AgentSession] {
        let none = home.appendingPathComponent("none")
        return SessionScanner(claudeRoot: none, codexRoot: none, geminiRoot: none, antigravityRoots: [], grokHome: home)
            .scan(live: [], claudeCwdCounts: [:], grokSessions: live ? [id] : [])
    }

    func testShowsConversationProjectModelAndUsage() throws {
        try endTurn(secondsAgo: 0.5)
        let session = try XCTUnwrap(scan().first)
        XCTAssertEqual(session.agentName, "Grok")
        XCTAssertEqual(session.title, "app")
        XCTAssertEqual(session.projectDirectory, "/Users/me/app")
        XCTAssertEqual(session.model, "grok-4.7")
        XCTAssertEqual(session.prompt, "修好登录")
        XCTAssertEqual(session.snippet, "已经修好")
        XCTAssertEqual(session.transcript.map(\.role), [.user, .assistant, .tool, .assistant], "环境说明不是用户说的话")
        XCTAssertEqual(session.transcript[2].text, "列出文件")
        XCTAssertEqual(session.metrics.totalTokens, 1000)
        XCTAssertEqual(try XCTUnwrap(session.metrics.cacheHitRate), 2.0 / 3, accuracy: 0.001)
        XCTAssertNil(session.metrics.contextTokens)
        XCTAssertNil(session.tokensPerSecond)

        let inspection = SessionScanner().inspect(session: session)
        XCTAssertEqual(inspection.metrics, session.metrics)
        XCTAssertTrue(inspection.steps.isEmpty)
    }

    func testRunningFollowsRecordedTurnEnds() throws {
        XCTAssertEqual(scan().first?.group, .working, "第一轮还没结束，没有用量文件")
        try endTurn(secondsAgo: 0.5)
        XCTAssertEqual(scan().first?.group, .open, "刚结束就是空闲，不等 30 秒")
        let short = try String(contentsOf: transcript, encoding: .utf8)
        try write([short, line("assistant", String(repeating: "长", count: 60_000))], to: transcript)
        XCTAssertEqual(scan().first?.group, .open, "回答长过读取窗口")
        try write([short], to: transcript)

        // 上一轮刚结束就接着问，之后长时间没有新内容
        let original = try String(contentsOf: transcript, encoding: .utf8)
        try write([original, line("user", "<user_query>\n再跑一遍\n</user_query>")], to: transcript, age: 300)
        try endTurn(secondsAgo: 301)
        XCTAssertEqual(scan().first?.group, .working)
        try write([original], to: transcript)

        // 长命令执行期间不写正文
        try endTurn(secondsAgo: 900)
        try setAge(600, of: transcript)
        XCTAssertEqual(scan().first?.group, .working)
        // 中途被杀的一轮没有结束记录
        try endTurn(secondsAgo: 9000)
        try setAge(3600, of: transcript)
        XCTAssertEqual(scan().first?.group, .open)
    }

    func testKeepsMarkupMessagesAndDropsTheRepeatAfterCompaction() throws {
        let query = "<user_query>\n{\"debug\":true}\n</user_query>"
        try write([line("user", query), line("user", query), line("assistant", "<result>ok</result>"),
                   line("user", "<user_info>\nmacOS\n</user_info>"), line("user", query)], to: transcript)
        XCTAssertEqual(scan().first?.transcript.map(\.text),
                       ["{\"debug\":true}", "{\"debug\":true}", "<result>ok</result>"], "真的连问两次要保留")

        let again = "<timestamp>Monday, Dec 28, 2026, 9:00 AM (UTC+8)</timestamp>\n<user_query>\n继续\n</user_query>"
        try write([line("user", again), line("user", "<timestamp>Monday, Dec 28, 2026, 9:00 AM (UTC+8)</timestamp>\n子代理完成"),
                   line("user", again), line("user", "<user_info>\nmacOS\n</user_info>"), line("assistant", "好"), line("user", again)],
                  to: transcript)
        XCTAssertEqual(scan().first?.transcript.map(\.text), ["继续", "继续", "好", "继续"])
    }

    func testDetailsFollowUsageWrittenBeforeTheTranscript() throws {
        let session = try XCTUnwrap(scan().first)
        let scanner = SessionScanner()
        XCTAssertEqual(scanner.inspect(session: session).metrics.totalTokens, 0)
        try endTurn(secondsAgo: 0)
        XCTAssertEqual(scanner.inspect(session: session).metrics.totalTokens, 1000)
    }

    func testClosedSessionIsRecentAndOldOnesAreHidden() throws {
        XCTAssertEqual(scan(live: false).first?.group, .recent)
        try setAge(7 * 3600, of: transcript)
        XCTAssertTrue(scan(live: false).isEmpty)
        XCTAssertEqual(scan(live: true).count, 1, "还开着的会话再久也要列出")
    }

    func testSubagents() throws {
        let folder = transcript.deletingLastPathComponent().appendingPathComponent("subagents")
        try write([line("user", "检查测试"), line("assistant", "都通过"), #"{"type":"turn_ended","status":"completed"}"#],
                  to: folder.appendingPathComponent("done.jsonl"), age: 5)
        try write([line("user", "检查文档"), line("assistant", "在看")], to: folder.appendingPathComponent("busy.jsonl"))
        try write([#"{"type":"turn_ended","status":"error","error":"x"}"#], to: folder.appendingPathComponent("failed.jsonl"))
        try endTurn(secondsAgo: 0.5)
        let children = try XCTUnwrap(scan().first).children
        XCTAssertEqual(children.map(\.nickname), ["检查文档", "检查测试"])
        XCTAssertEqual(children.map(\.isBusy), [true, false])
    }

    func testDiscoveryNeedsBothRegistrationAndARunningProcess() {
        let records = [GrokSessionRecord(sessionID: "a", pid: 7, cwd: "/w"), GrokSessionRecord(sessionID: "b", pid: 7, cwd: "/w"),
                       GrokSessionRecord(sessionID: "crashed", pid: 8, cwd: nil), GrokSessionRecord(sessionID: "reused", pid: 9, cwd: nil)]
        let discovery = ProcessDiscovery(grokRecords: { records })
        let snapshots = discovery.snapshots(psOut: "7 1 ttys001 /Users/me/.grok/bin/grok\n9 1 ttys002 vim grok\n10 1 ?? grok") { pids in
            XCTAssertEqual(pids, [])
            return [:]
        }
        XCTAssertEqual(snapshots.map(\.grokSessionID), ["a", "b"])
        XCTAssertEqual(snapshots.map(\.pid), [7, 7])

        var tracker = LivenessTracker()
        XCTAssertEqual(tracker.update(snapshots: snapshots).grokSessions, ["a", "b"])
        XCTAssertEqual(tracker.update(snapshots: []).grokSessions, ["a", "b"], "漏检一次不算退出")
        XCTAssertEqual(tracker.update(snapshots: []).grokSessions, [])

        var session = AgentSession(id: "/x/a.jsonl", kind: .grok, title: "", snippet: "", model: "", lastModified: Date())
        session.isLive = true
        session.resolveProcess(from: snapshots)
        XCTAssertEqual(session.pid, 7)
    }

    func testRegistrationFile() throws {
        try write([#"[{"session_id":"a","pid":7,"pid_start":1,"cwd":"/w"},{"session_id":"b"},{"pid":3}]"#],
                  to: home.appendingPathComponent("active_sessions.json"))
        XCTAssertEqual(GrokSessionRecord.load(home: home), [GrokSessionRecord(sessionID: "a", pid: 7, cwd: "/w")])
        try write(["{"], to: home.appendingPathComponent("active_sessions.json"))
        XCTAssertEqual(GrokSessionRecord.load(home: home), [])
    }

    /// v0.2.1-rc19 及以前遇到不认识的 `kind` 会放弃整次同步，连额度也不更新。
    func testSyncedSessionStaysReadableForOlderVersions() throws {
        let session = try XCTUnwrap(scan().first)
        let snapshot = ClusterSessionSnapshot(nodeID: "n", nodeName: "Mini", slot: 0, observedAt: Date(),
                                              session: SyncedSession(session, parentID: nil))
        let data = try ClusterCrypto.encoder.encode(snapshot)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let kind = try XCTUnwrap((object["session"] as? [String: Any])?["kind"] as? String)
        XCTAssertTrue(["Claude Code", "Codex", "Gemini CLI"].contains(kind), kind)
        let decoded = try ClusterCrypto.decoder.decode(ClusterSessionSnapshot.self, from: data)
        XCTAssertEqual(ClusterSessionSnapshot.roots([decoded]).first?.agentName, "Grok")
    }

    /// 墨水屏端只认 Claude、Codex 和 Gemini，三个位置要留给它们。
    func testDeviceSummarySkipsGrok() throws {
        var claude = AgentSession(id: "/c.jsonl", kind: .claude, title: "c", snippet: "", model: "",
                                  lastModified: Date().addingTimeInterval(-60))
        claude.isLive = true
        XCTAssertEqual(StatusService.sessionSummaries(scan() + [claude]).map(\.provider), ["claude"])
    }
}
