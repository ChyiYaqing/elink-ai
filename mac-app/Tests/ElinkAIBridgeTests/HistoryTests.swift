import SQLite3
import XCTest
@testable import ElinkAIBridge

final class HistoryTests: XCTestCase {
    private var root: URL!
    private var archive: HistoryArchive!
    private var scanner: HistoryScanner!
    private let timestamp = "2026-01-02T03:04:05.123Z"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        archive = HistoryArchive(store: UsageStore(path: root.appendingPathComponent("usage.db").path))
        scanner = HistoryScanner(archive: archive, home: root, nodeID: "test-node")
    }

    override func tearDownWithError() throws {
        scanner = nil
        archive = nil
        try FileManager.default.removeItem(at: root)
    }

    func testClaudeUsesFirstEntrypointAndRetainsOnlyDistinctVisibleText() throws {
        let visible = "请解释 <system-reminder>标签示例</system-reminder>"
        let openTag = "<system-reminder>未闭合的用户输入"
        let long = "  " + String(repeating: "原文🙂", count: 12_000) + "\n"
        let user = claude("human", "u", "user", "cli", visible)
        let answer = claude("human", "a", "assistant", "sdk-cli", [
            ["type": "thinking", "thinking": "exclude"],
            ["type": "text", "text": long],
            ["type": "tool_use", "name": "exclude"],
        ])
        try jsonl(".claude/projects/project/human.jsonl", [
            ["type": "attachment", "entrypoint": "sdk-cli", "attachment": ["type": "exclude"]],
            user, user, answer, answer,
            claude("human", "r", "user", "cli", [["type": "tool_result", "content": "exclude"]]),
            claude("human", "m", "user", "cli", "<system-reminder>injected</system-reminder>", flags: ["isMeta": true]),
            claude("human", "s", "assistant", "cli", "sidechain", flags: ["isSidechain": true]),
            claude("human", "c", "user", "cli", "summary", flags: ["isCompactSummary": true]),
            claude("human", "lc", "user", "cli", "<local-command-caveat>CLI marker</local-command-caveat>",
                   flags: ["isMeta": true]),
            claude("human", "l", "user", "cli", "<local-command-stdout>tool output</local-command-stdout>"),
            claude("human", "o", "user", "cli", openTag),
        ])
        try jsonl(".claude/projects/project/automation.jsonl", [
            claude("automation", "1", "user", "sdk-custom", "automation"),
            claude("automation", "2", "assistant", "cli", "still automation"),
        ])
        let result = try scanner.scan()
        XCTAssertEqual(result.failedSources, 0)
        let sessions = try archive.sessions()
        XCTAssertEqual(sessions.map(\.key.sessionID), ["human"])
        XCTAssertEqual(sessions.first?.projectDirectory, "/synthetic/project")
        XCTAssertEqual(try texts(.claude, "human"), [visible, long, openTag])
        XCTAssertEqual(try scanner.scan().writes, 0)
    }

    func testClaudeRetainsSlashArgumentsAndExcludesTaskAndBashRecords() throws {
        let blocks = ["<command-name>/x</command-name>", "<command-message>x</command-message>",
                      "<command-args>修订示例</command-args>"]
        let orders = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        var rows = orders.enumerated().map { index, order in
            claude("cleanup", "command-\(index)", "user", "cli", order.map { blocks[$0] }.joined())
        }
        rows += [
            claude("cleanup", "empty", "user", "cli", blocks[0] + blocks[1] + "<command-args> </command-args>"),
            claude("cleanup", "task-origin", "user", "cli", "系统任务", flags: ["origin": ["kind": "task-notification"]]),
            claude("cleanup", "task-fallback", "user", "cli", "<task-notification>注入</task-notification>"),
            claude("cleanup", "task-literal", "user", "cli", "<task-notification>用户示例</task-notification>",
                   flags: ["origin": ["kind": "human"]]),
            claude("cleanup", "bash-input", "user", "cli", "<bash-input>命令</bash-input>"),
            claude("cleanup", "bash-output", "user", "cli", "<bash-stdout>输出</bash-stdout>\n<bash-stderr>错误</bash-stderr>"),
            claude("cleanup", "bash-error", "user", "cli", "<bash-stderr>单独错误</bash-stderr>"),
            claude("cleanup", "bash-literal", "user", "cli", "<bash-input>未闭合示例"),
        ]
        try jsonl(".claude/projects/project/cleanup.jsonl", rows)
        XCTAssertEqual(try scanner.scan().failedSources, 0)
        XCTAssertEqual(try texts(.claude, "cleanup"), Array(repeating: "/x 修订示例", count: 6)
                       + ["<task-notification>用户示例</task-notification>", "<bash-input>未闭合示例"])
    }

    func testGrokUnwrapsUserQueryAndDiscardsIndependentUserInfo() throws {
        try jsonl(".grok/sessions/project/wrappers/chat_history.jsonl", [
            ["type": "user", "content": [["type": "text", "text": "<user_info>上下文</user_info>\n附加环境"]]],
            ["type": "user", "content": [["type": "text", "text": "<user_query>\n 保留 <user_info>用户示例</user_info> \n</user_query>\n<system-reminder>注入</system-reminder>"]]],
            ["type": "user", "content": "<user_query>未闭合的示例"],
        ])
        XCTAssertEqual(try scanner.scan().failedSources, 0)
        XCTAssertEqual(try texts(.grok, "wrappers"), [" 保留 <user_info>用户示例</user_info> ", "<user_query>未闭合的示例"])
    }

    func testSearchReturnsContextAndLimitsDefaultResultCount() throws {
        let before = String(repeating: "前", count: 100)
        let after = String(repeating: "后", count: 100)
        let records = (0..<205).map { index in
            claude("many", String(index), "user", "cli", before + "SyNc" + after)
        }
        try jsonl(".claude/projects/project/many.jsonl", records)
        XCTAssertEqual(try scanner.scan().failedSources, 0)
        let hits = try archive.search("sync")
        XCTAssertEqual(hits.count, 200)
        XCTAssertEqual(try archive.search("sync", limit: 2).map(\.message.seq), [0, 1])
        XCTAssertTrue(try archive.search("sync", limit: 0).isEmpty)
        XCTAssertEqual(hits.first?.message.text,
                       String(repeating: "前", count: 60) + "SyNc" + String(repeating: "后", count: 60))
        XCTAssertEqual(try archive.messages(for: key(.claude, "many")).first?.text, before + "SyNc" + after)
    }

    func testAntigravityWorkspaceReadsCheckpointWithoutSHM() throws {
        let path = ".gemini/antigravity-cli/conversations/demo.db"
        let db = try database(path)
        let uri = Data("file:///synthetic/project".utf8)
        let fields = Data([10, UInt8(uri.count)]) + uri + Data([18, UInt8(uri.count)]) + uri
        let metadata = Data([10, UInt8(fields.count)]) + fields
        let hex = metadata.map { String(format: "%02x", $0) }.joined()
        defer { sqlite3_close(db) }
        try HistorySQLite.execute(db, """
            PRAGMA journal_mode=DELETE;
            CREATE TABLE trajectory_metadata_blob (id TEXT, data BLOB);
            INSERT INTO trajectory_metadata_blob VALUES ('main', X'\(hex)');
            """)
        try write(path + "-wal", Data())
        let transcript = root.appendingPathComponent(".gemini/antigravity-cli/brain/demo/.system_generated/logs/transcript_full.jsonl")
        XCTAssertEqual(AntigravityWorkspace.directory(for: transcript), "/synthetic/project")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(path + "-shm").path))
    }

    func testHalfLineUnchangedReplacementAndSourceDisappearance() throws {
        let path = ".claude/projects/project/session.jsonl"
        let first = claude("session", "1", "user", "cli", "问题")
        let second = claude("session", "2", "assistant", "cli", "回答")
        let partial = try JSONSerialization.data(withJSONObject: second, options: [.sortedKeys])
        let file = try jsonl(path, [first])
        try append(partial.dropLast(3), to: file)
        XCTAssertGreaterThan(try scanner.scan().writes, 0)
        XCTAssertEqual(try texts(.claude, "session"), ["问题"])
        XCTAssertEqual(try scanner.scan().writes, 0)

        try append(Data(partial.suffix(3)) + Data([10]), to: file)
        XCTAssertGreaterThan(try scanner.scan().writes, 0)
        XCTAssertEqual(try texts(.claude, "session"), ["问题", "回答"])

        try jsonl(path, [first, claude("session", "2", "assistant", "cli", "更新")])
        XCTAssertGreaterThan(try scanner.scan().writes, 0)
        XCTAssertEqual(try texts(.claude, "session"), ["问题", "更新"])
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(try scanner.scan().writes, 0)
        XCTAssertEqual(try texts(.claude, "session"), ["问题", "更新"])
    }

    func testUnchangedFingerprintSkipsParsing() throws {
        let file = try jsonl(".claude/projects/project/fingerprint.jsonl", [
            claude("fingerprint", "1", "user", "cli", "first"),
        ])
        let fixed = Date(timeIntervalSince1970: 1_700_000_000)
        let fm = FileManager.default
        try fm.setAttributes([.modificationDate: fixed], ofItemAtPath: file.path)
        let initial = try XCTUnwrap(HistorySource.read(file))
        XCTAssertGreaterThan(try scanner.scan().writes, 0)

        let data = try Data(contentsOf: file)
        let rewritten = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "first", with: "other")
        try Data(rewritten.utf8).write(to: file)
        try fm.setAttributes([.modificationDate: fixed], ofItemAtPath: file.path)
        XCTAssertEqual(HistorySource.read(file), initial)
        XCTAssertEqual(try scanner.scan().writes, 0)
        XCTAssertEqual(try texts(.claude, "fingerprint"), ["first"])

        try fm.setAttributes([.modificationDate: fixed.addingTimeInterval(1)], ofItemAtPath: file.path)
        XCTAssertGreaterThan(try scanner.scan().writes, 0)
        XCTAssertEqual(try texts(.claude, "fingerprint"), ["other"])
    }

    func testContinuationRescansPreviouslyExcludedSessionAndPreservesUserMarkup() throws {
        try jsonl(".claude/projects/project/continued.jsonl", [
            claude("continued", "1", "user", "sdk-cli", "<elink-history>旧对话</elink-history>\n\n继续"),
            claude("continued", "2", "assistant", "sdk-cli", "新回答"),
            claude("continued", "3", "user", "sdk-cli", "<elink-history>用户自己的示例</elink-history>"),
        ])
        XCTAssertGreaterThan(try scanner.scan().writes, 0)
        XCTAssertTrue(try archive.sessions().isEmpty)
        try archive.store.writeHistory { db in
            try HistorySQLite.execute(db, """
                INSERT INTO history_continuations VALUES ('claude', 'continued', 'other-node', 'parent')
                """)
        }
        // 模拟应用重启，继续关系仍能触发重扫已记过进度的文件。
        scanner = HistoryScanner(archive: archive, home: root, nodeID: "test-node")
        XCTAssertGreaterThan(try scanner.scan().writes, 0)
        XCTAssertEqual(try texts(.claude, "continued"), ["继续", "新回答", "<elink-history>用户自己的示例</elink-history>"])
        XCTAssertEqual(try archive.sessions().first?.continuedFrom, HistoryOrigin(nodeID: "other-node", sessionID: "parent"))
        XCTAssertEqual(try scanner.scan().writes, 0)
    }

    func testCodexProjectionRolloutAndCompressedSkip() throws {
        let reply = #"<send_user_message_question_reply>[{"answer":"回答甲"},{"answer":"回答乙"}]</send_user_message_question_reply>"#
        let raw = try jsonl(".codex/sessions/2026/rollout-fallback.jsonl", [
            ["type": "session_meta", "payload": ["id": "fallback", "source": "vscode"]],
            ["type": "event_msg", "timestamp": timestamp, "payload": ["type": "user_message", "message": reply]],
            ["type": "event_msg", "timestamp": timestamp, "payload": ["type": "agent_message", "message": "legacy copy"]],
            ["type": "event_msg", "timestamp": timestamp, "payload": ["type": "item_completed",
                "item": ["id": "a", "type": "AgentMessage", "content": [["type": "OutputText", "text": "ignored"],
                                                                      ["type": "text", "text": "fallback answer"]]]]],
            ["type": "event_msg", "payload": ["type": "agent_reasoning", "message": "exclude"]],
        ])
        let compressed = try write(".codex/sessions/2026/rollout-old.jsonl.zst", Data([1, 2, 3]))
        let projected = try jsonl(".codex/sessions/2026/rollout-projected.jsonl", [
            ["type": "session_meta", "payload": ["id": "projected", "source": "cli"]],
            ["type": "event_msg", "payload": ["type": "user_message", "message": "ignore rollout"]],
        ])
        let state = try database(".codex/state_5.sqlite")
        defer { sqlite3_close(state) }
        try HistorySQLite.execute(state, """
            CREATE TABLE threads(id TEXT, source TEXT, rollout_path TEXT, cwd TEXT, title TEXT, model TEXT,
                                 created_at INTEGER, updated_at_ms INTEGER)
            """)
        for (id, source, file) in [("projected", "cli", projected.path), ("fallback", "vscode", raw.path),
                                   ("old", "cli", compressed.deletingPathExtension().path),
                                   ("batch", "exec", ""), ("child", "{\"subagent\":\"spawn\"}", ""),
                                   ("continued", "exec", "")] {
            try HistorySQLite.run(state, "INSERT INTO threads VALUES (?, ?, ?, '/synthetic/codex', ?, 'model', 10, 20500)",
                                  [.text(id), .text(source), .text(file), .text(id)])
        }
        try archive.store.writeHistory {
            try HistorySQLite.execute($0, "INSERT INTO history_continuations VALUES ('codex', 'continued', 'other', 'parent')")
        }
        let history = try database(".codex/thread_history_1.sqlite")
        defer { sqlite3_close(history) }
        try HistorySQLite.execute(history, """
            CREATE TABLE thread_items(thread_id TEXT, turn_id TEXT, item_id TEXT, rollout_ordinal INTEGER,
                                      item_type TEXT, item_json TEXT, created_at_ms INTEGER)
            """)
        for id in ["projected", "batch", "child", "continued"] {
            let question = id == "continued" ? "<elink-history>上下文</elink-history>\n提问" : reply
            let entries = [
                ("b", 2, "agentMessage", ["type": "agentMessage", "text": "投影回答"]),
                ("a", 0, "userMessage", ["type": "userMessage", "content": [
                    ["type": "text", "text": question], ["type": "image", "text": "exclude"],
                ]]),
                ("tool", 1, "commandExecution", ["type": "commandExecution", "text": "exclude"]),
            ]
            for (item, ordinal, type, record) in entries {
                let json = String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
                try HistorySQLite.run(history, "INSERT INTO thread_items VALUES (?, 'turn', ?, ?, ?, ?, 15000)",
                                      [.text(id), .text(item), .integer(Int64(ordinal)), .text(type), .text(json)])
            }
        }

        let result = try scanner.scan()
        XCTAssertEqual(result.failedSources, 0)
        XCTAssertEqual(result.skippedCompressedCodex, 1)
        XCTAssertEqual(Set(try archive.sessions().map(\.key.sessionID)), ["projected", "fallback", "continued"])
        XCTAssertEqual(try texts(.codex, "projected"), ["回答甲\n回答乙", "投影回答"])
        XCTAssertEqual(try texts(.codex, "fallback"), ["回答甲\n回答乙", "fallback answer"])
        XCTAssertEqual(try texts(.codex, "continued"), ["提问", "投影回答"])
        XCTAssertEqual(try archive.messages(for: key(.codex, "projected")).first?.sentAt, Date(timeIntervalSince1970: 15))
        scanner = HistoryScanner(archive: archive, home: root, nodeID: "test-node")
        let repeated = try scanner.scan()
        XCTAssertEqual(repeated.writes, 0)
        XCTAssertEqual(repeated.skippedCompressedCodex, 1)

        // 续聊从 rollout 归档了新一轮，投影还停在上一轮时不能倒退；投影追上后照常更新。
        func turn(_ role: String, _ text: String) -> [String: Any] {
            ["type": "event_msg", "timestamp": timestamp, "payload": ["type": role, "message": text]]
        }
        try jsonl(".codex/sessions/2026/rollout-projected.jsonl", [
            ["type": "session_meta", "payload": ["id": "projected", "source": "cli"]],
            turn("user_message", "回答甲\n回答乙"), turn("agent_message", "投影回答"),
            ["type": "event_msg", "payload": ["type": "task_complete"]],
            turn("user_message", "新问题"), turn("agent_message", "新回答"),
        ])
        let grown = ["回答甲\n回答乙", "投影回答", "新问题", "新回答"]
        XCTAssertEqual(try scanner.archiveChat(key(.codex, "projected"))?.messages.map(\.text), grown)
        try HistorySQLite.execute(state, "UPDATE threads SET updated_at_ms = 30500")
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.codex, "projected"), grown)
        // rollout 压缩后只剩落后的投影，定向归档也不能倒退。
        let zipped = URL(fileURLWithPath: projected.path + ".zst")
        try FileManager.default.moveItem(at: projected, to: zipped)
        XCTAssertEqual(try scanner.archiveChat(key(.codex, "projected"))?.messages.map(\.text), grown)
        try FileManager.default.moveItem(at: zipped, to: projected)
        try HistorySQLite.execute(history, """
            INSERT INTO thread_items VALUES ('projected', 'next', 'c', 3, 'userMessage',
                '{"type":"userMessage","content":[{"type":"text","text":"新问题"}]}', 16000);
            INSERT INTO thread_items VALUES ('projected', 'next', 'd', 4, 'agentMessage',
                '{"type":"agentMessage","text":"新回答（投影）"}', 17000);
            """)
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.codex, "projected").last, "新回答（投影）")
    }

    func testAntigravityPrefersFullAndKeepsMarkupInsideUserRequest() throws {
        let prefix = ".gemini/antigravity-cli/brain/"
        let userText = "<system-reminder>用户输入</system-reminder> 和 </USER_REQUEST>"
        let user = ["type": "USER_INPUT", "source": "USER_EXPLICIT", "created_at": timestamp,
                    "content": "<USER_REQUEST>\n\(userText)\n</USER_REQUEST>\n<SYSTEM_MESSAGE>exclude</SYSTEM_MESSAGE>"]
        func file(_ id: String, _ name: String) -> String { prefix + id + "/.system_generated/logs/" + name + ".jsonl" }
        try jsonl(file("full", "transcript"), [user, ["type": "PLANNER_RESPONSE", "content": "截断版"]])
        let full = try jsonl(file("full", "transcript_full"), [
            user, ["type": "USER_INPUT", "source": "SYSTEM", "content": "<USER_REQUEST>exclude</USER_REQUEST>"],
            ["type": "GENERIC", "content": "exclude"], ["type": "CHECKPOINT", "content": "exclude"],
            ["type": "USER_INPUT", "content": "<USER_REQUEST>来源不明的残片"],
            ["type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>未闭合的原文"],
            ["type": "PLANNER_RESPONSE", "content": "完整版", "thinking": "exclude", "model": "agy-model"],
        ])
        try jsonl(file("short", "transcript"), [user, ["type": "PLANNER_RESPONSE", "content": "回退正文"]])
        XCTAssertEqual(try scanner.scan().failedSources, 0)
        XCTAssertEqual(try texts(.antigravity, "full"), [userText, "<USER_REQUEST>未闭合的原文", "完整版"])
        XCTAssertEqual(try texts(.antigravity, "short"), [userText, "回退正文"])
        try FileManager.default.removeItem(at: full)
        XCTAssertEqual(try scanner.scan().writes, 0)
        XCTAssertEqual(try texts(.antigravity, "full"), [userText, "<USER_REQUEST>未闭合的原文", "完整版"])

        // 规则升级和续聊后的定向归档，都不能让截断版盖掉完整版。
        try archive.store.writeHistory { try HistorySQLite.execute($0, "UPDATE history_extraction_version SET version = 1") }
        scanner = nil
        archive = nil
        archive = HistoryArchive(store: UsageStore(path: root.appendingPathComponent("usage.db").path))
        scanner = HistoryScanner(archive: archive, home: root, nodeID: "test-node")
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.antigravity, "full").last, "完整版")
        XCTAssertEqual(try scanner.archiveChat(key(.antigravity, "full"))?.messages.last?.text, "完整版")
        XCTAssertFalse(try scanner.hasChatSource(key(.antigravity, "full")))
        XCTAssertTrue(try scanner.hasChatSource(key(.antigravity, "short")))
    }

    func testAntigravityPlanPrefixAndContinuedTitle() throws {
        let file = ".gemini/antigravity-cli/brain/plan/.system_generated/logs/transcript_full.jsonl"
        try jsonl(file, [
            ["type": "USER_INPUT", "content": "<USER_REQUEST>/plan <elink-history>旧内容</elink-history>\n\n新问题</USER_REQUEST>"],
            ["type": "USER_INPUT", "content": "<USER_REQUEST>/other 保留</USER_REQUEST>"],
        ])
        try scanner.recordContinuation(key(.antigravity, "plan"), from: key(.antigravity, "origin"))
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.antigravity, "plan"), ["新问题", "/other 保留"])
        XCTAssertEqual(try archive.sessions().first?.title, "新问题")
    }

    func testGrokMatchesUpdateTextAndLeavesAmbiguousTimesEmpty() throws {
        let folder = ".grok/sessions/project/timed/"
        try jsonl(folder + "chat_history.jsonl", [
            ["type": "user", "content": "<user_query>确切问题</user_query>"],
            ["type": "assistant", "content": "分块答案"],
            ["type": "assistant", "content": "重复正文"],
            ["type": "assistant", "content": "没有来源"],
        ])
        func row(_ type: String, _ text: String, _ second: Int, micros: Int? = nil, chunk: String = "a") -> [String: Any] {
            var row: [String: Any] = ["timestamp": second, "params": ["sessionId": "timed",
                "update": ["sessionUpdate": type, "content": ["type": "text", "text": text]],
                "_meta": ["promptId": "p", "chunkId": chunk]]]
            if let micros { row["timestamp_us"] = micros }
            return row
        }
        try jsonl(folder + "updates.jsonl", [
            row("user_message_chunk", "确切问题", 10),
            row("agent_message_chunk", "分块", 11, micros: 11_250_000),
            row("agent_message_chunk", "答案", 12),
            row("agent_message_chunk", "重复正文", 15, chunk: "b"),
            row("agent_message_chunk", "重复正文", 16, chunk: "c"),
        ])
        _ = try scanner.scan()
        XCTAssertEqual(try archive.messages(for: key(.grok, "timed")).map(\.sentAt),
                       [Date(timeIntervalSince1970: 10), Date(timeIntervalSince1970: 11.25), nil, nil])
    }

    func testExtractionVersionRescansUnchangedSourceAndRetainsDeletedArchive() throws {
        let old = try jsonl(".claude/projects/project/removed.jsonl",
                            [claude("removed", "one", "user", "cli", "已归档的提问")])
        try jsonl(".claude/projects/project/unchanged.jsonl",
                  [claude("unchanged", "two", "user", "cli", "重新提取的提问")])
        _ = try scanner.scan()
        try FileManager.default.removeItem(at: old)
        try archive.store.writeHistory { db in
            try HistorySQLite.execute(db, """
                UPDATE history_extraction_version SET version = 1;
                UPDATE history_sessions SET title = '旧版标题' WHERE session_id = 'unchanged';
                """)
        }
        XCTAssertEqual(try scanner.scan().writes, 0)
        scanner = nil
        archive = nil
        archive = HistoryArchive(store: UsageStore(path: root.appendingPathComponent("usage.db").path))
        XCTAssertTrue(try archive.read { try HistoryArchive.sources($0) }.values.allSatisfy { $0.modifiedAt == -1 && $0.size > 0 })
        scanner = HistoryScanner(archive: archive, home: root, nodeID: "test-node")
        XCTAssertGreaterThan(try scanner.scan().writes, 0)
        XCTAssertEqual(try archive.sessions().first { $0.key.sessionID == "unchanged" }?.title, "重新提取的提问")
        XCTAssertEqual(try texts(.claude, "removed"), ["已归档的提问"])
        XCTAssertEqual(try scanner.scan().writes, 0)
    }

    func testGeminiReplaysUpdatesDeduplicatesAndSkipsUnansweredSessions() throws {
        let base = ".gemini/tmp/synthetic/chats/"
        let user = gemini("u", "user", "<session_context>用户例子</session_context>")
        var answer = gemini("a", "gemini", "最终回答")
        answer["thoughts"] = [["text": "exclude"]]
        answer["toolCalls"] = [["name": "exclude"]]
        let injection = gemini("i", "user", [
            ["text": "<session_context>\nThis is the Gemini CLI. We are setting up the context for our chat.\n测试\n</session_context>"],
        ])
        var prettyUser = gemini("u2", "user", [["text": "expanded"], ["text": "<hook_context>hide</hook_context>"]])
        prettyUser["displayContent"] = [["text": "原话"]]
        let log = try jsonl(base + "replay.jsonl", [
            ["sessionId": "replay", "directories": ["/synthetic/gemini"], "startTime": timestamp],
            gemini("discard", "user", "被回退"),
            ["$set": ["messages": [injection, user, prettyUser, gemini("a", "gemini", "旧回答")]]],
            answer, answer, gemini("tool", "tool", "exclude"),
        ])
        try json(base + "plain.json", [
            "sessionId": "plain", "messages": [user, user, answer, answer],
        ])
        try json(base + "unanswered.json", ["sessionId": "unanswered", "messages": [user]])
        XCTAssertEqual(try scanner.scan().failedSources, 0)
        XCTAssertEqual(Set(try archive.sessions().map(\.key.sessionID)), ["plain", "replay"])
        XCTAssertEqual(try texts(.gemini, "replay"), ["<session_context>用户例子</session_context>", "原话", "最终回答"])
        XCTAssertEqual(try texts(.gemini, "plain"), ["<session_context>用户例子</session_context>", "最终回答"])
        try append(try JSONSerialization.data(withJSONObject: ["$rewindTo": "a"]) + Data([10]), to: log)
        XCTAssertGreaterThan(try scanner.scan().writes, 0)
        XCTAssertEqual(try archive.sessions().map(\.key.sessionID), ["plain"])

        // 回答那一行没写完或已损坏，不等于用户撤销了回答。
        let meta: [String: Any] = ["sessionId": "partial", "startTime": timestamp]
        let partial = try jsonl(base + "partial.jsonl", [meta, user, answer])
        _ = try scanner.scan()
        let archived = try texts(.gemini, "partial")
        XCTAssertEqual(archived.last, "最终回答")
        try jsonl(base + "partial.jsonl", [meta, user])
        try append(JSONSerialization.data(withJSONObject: answer), to: partial)
        XCTAssertEqual(try scanner.scan().failedSources, 0)
        XCTAssertEqual(try texts(.gemini, "partial"), archived)
        // 恰好截在完整的提问之后，或多轮时只坏了最后一个回答，也一样。
        try jsonl(base + "partial.jsonl", [meta, user])
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.gemini, "partial"), archived)
        let later = [gemini("u3", "user", "第二问"), gemini("a3", "gemini", "第二答")]
        try jsonl(base + "partial.jsonl", [meta, user, answer] + later)
        _ = try scanner.scan()
        let both = archived + ["第二问", "第二答"]
        XCTAssertEqual(try texts(.gemini, "partial"), both)
        try jsonl(base + "partial.jsonl", [meta, user, answer, later[0]])
        try append(Data("{损坏\n".utf8), to: partial)
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.gemini, "partial"), both)
        XCTAssertEqual(try scanner.scan().writes, 0)
    }

    func testGeminiKeepsArchiveWhenLogIsDamagedButAppliesRemovals() throws {
        let path = ".gemini/tmp/synthetic/chats/log.jsonl"
        let rounds = (1...3).map {
            [gemini("u\($0)", "user", "第\($0)问"), gemini("a\($0)", "gemini", "第\($0)答")]
        }
        let meta: [String: Any] = ["sessionId": "log", "startTime": timestamp]
        // 开头有过一次整体改写和撤回，之后又聊了三轮。
        let start: [[String: Any]] = [meta, gemini("old", "user", "撤回的提问"), ["$rewindTo": "old"],
                                      ["$set": ["messages": rounds[0]]]]
        let log = try jsonl(path, start + rounds[1] + rounds[2])
        _ = try scanner.scan()
        let all = ["第1问", "第1答", "第2问", "第2答", "第3问", "第3答"]
        XCTAssertEqual(try texts(.gemini, "log"), all)

        // 截断在完整行之后。规则版本变化后重新提取，也不能让残缺日志覆盖归档。
        try jsonl(path, start + rounds[1])
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.gemini, "log"), all)
        try archive.store.writeHistory { db in
            try HistorySQLite.execute(db, "UPDATE history_extraction_version SET version = 0")
            try HistoryArchive.invalidateOldExtraction(in: db)
        }
        scanner = HistoryScanner(archive: archive, home: root, nodeID: "test-node")
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.gemini, "log"), all)

        // 中间的回答损坏，后面仍有有效消息。
        try jsonl(path, start + [rounds[1][0]])
        try append(Data(("{损坏" + String(repeating: "x", count: 500) + "\n").utf8), to: log)
        for record in rounds[2] {
            try append(JSONSerialization.data(withJSONObject: record) + Data([10]), to: log)
        }
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.gemini, "log"), all)

        // 日志恢复完整后，删除末尾回答是有效操作。
        try jsonl(path, start + rounds[1] + rounds[2] + [["$patch": ["removeIds": ["a3"]]]])
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.gemini, "log"), Array(all.dropLast()))
        try append(JSONSerialization.data(withJSONObject: ["$patch": ["removeIds": ["a1", "a2"]]]) + Data([10]), to: log)
        _ = try scanner.scan()
        XCTAssertTrue(try archive.sessions().isEmpty)
    }

    func testGeminiKeepsUpdatingAfterAnOldDamagedLine() throws {
        let path = ".gemini/tmp/synthetic/chats/bad.jsonl"
        let log = try jsonl(path, [["sessionId": "bad", "startTime": timestamp],
                                   gemini("u1", "user", "问"), gemini("a1", "gemini", "答")])
        try append(Data("{损坏\n".utf8), to: log)
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.gemini, "bad"), ["问", "答"])
        for record in [gemini("u2", "user", "再问"), gemini("a2", "gemini", "再答")] {
            try append(JSONSerialization.data(withJSONObject: record) + Data([10]), to: log)
        }
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.gemini, "bad"), ["问", "答", "再问", "再答"])
    }

    func testGeminiRemovesLastAnswerFromLogWithoutRewinds() throws {
        let log = try jsonl(".gemini/tmp/synthetic/chats/clean.jsonl", [
            ["sessionId": "clean", "startTime": timestamp], gemini("u1", "user", "问"), gemini("a1", "gemini", "答"),
            gemini("u2", "user", "再问"), gemini("a2", "gemini", "再答"),
        ])
        _ = try scanner.scan()
        try append(JSONSerialization.data(withJSONObject: ["$patch": ["removeIds": ["a2"]]]) + Data([10]), to: log)
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.gemini, "clean"), ["问", "答", "再问"])
    }

    private func grokHost(_ id: String, _ records: [[String: Any]], meta: [String: Any] = [:],
                          files: [String: String] = [:]) throws {
        try jsonl(".grok/agent-host/projects/demo/agent-transcripts/\(id)/\(id).jsonl", records)
        let base: [String: Any] = ["sessionId": id, "origin": "host-native", "title": "标题",
                                   "workspacePaths": ["/synthetic/grok"],
                                   "createdAtMs": 1_798_000_000_000, "updatedAtMs": 1_798_100_000_000]
        try json(".grok/agent-host/sessions/\(id)/meta.json", base.merging(meta) { $1 })
        for (name, body) in files { try write(".grok/agent-host/sessions/\(id)/\(name)", Data(body.utf8)) }
    }

    private func grokHost(_ role: String, _ parts: String...) -> [String: Any] {
        ["role": role, "message": ["content": parts.map { ["type": "text", "text": $0] }]]
    }

    func testGrokHostTranscriptKeepsOnlyRealPromptsAndAnswers() throws {
        let stamp = "<timestamp>Sunday, Dec 27, 2026, 7:15 PM (UTC+8)</timestamp>\n"
        let repeated = grokHost("user", stamp + "<user_query>\n继续\n</user_query>")
        var answer = grokHost("assistant", "第一答")
        answer["message"] = ["content": [["type": "text", "text": "第一答"],
                                         ["type": "tool_use", "id": "t", "name": "exclude", "input": ["text": "exclude"]]]]
        try grokHost("host", [
            grokHost("user", stamp + "<user_query>\n看看 </user_query> 标签\n</user_query>\n<manually_attached_skills>\nexclude\n</user_query>\n</manually_attached_skills>"),
            answer,
            ["role": "assistant", "message": ["content": [["type": "tool_use", "id": "t", "name": "exclude", "input": [:]]]]],
            grokHost("user", stamp + "子代理状态 exclude"),
            grokHost("user", stamp + "\n<user_query>Perform any necessary follow-up actions. exclude</user_query>"),
            repeated, repeated,
            // 压缩上下文后会重写环境说明和当前这条提问。
            grokHost("user", "<available_subagent_types>exclude</available_subagent_types>"), repeated,
            grokHost("assistant", "第二答"),
        ], files: ["grok-session-model": "grok-test\n"])
        XCTAssertEqual(try scanner.scan().failedSources, 0)
        XCTAssertEqual(try texts(.grok, "host"), ["看看 </user_query> 标签", "第一答", "继续", "继续", "第二答"])
        let session = try XCTUnwrap(try archive.sessions().first)
        XCTAssertEqual(session.title, "标题")
        XCTAssertEqual(session.projectDirectory, "/synthetic/grok")
        XCTAssertEqual(session.model, "grok-test")
        XCTAssertEqual(session.startedAt, Date(timeIntervalSince1970: 1_798_000_000))
        XCTAssertEqual(try archive.messages(for: key(.grok, "host")).first?.sentAt,
                       ISO8601DateFormatter().date(from: "2026-12-27T19:15:00+08:00"))
        XCTAssertEqual(try scanner.scan().writes, 0)
    }

    func testGrokHostSkipsHeadlessUnlessContinuedInElink() throws {
        let records = [grokHost("user", "<user_query>\n问\n</user_query>"), grokHost("assistant", "答")]
        for id in ["script", "continued", "chatted"] { try grokHost(id, records, files: ["grok-headless": ""]) }
        try scanner.recordContinuation(key(.grok, "continued"), from: key(.claude, "source"))
        _ = try scanner.scan()
        XCTAssertEqual(try archive.sessions().map(\.key.sessionID), ["continued"])
        XCTAssertNotNil(try scanner.archiveChat(key(.grok, "chatted"), notify: false))
        let more = records + [grokHost("user", "<user_query>\n再问\n</user_query>")]
        for id in ["script", "chatted"] { try grokHost(id, more, files: ["grok-headless": ""]) }
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.grok, "chatted"), ["问", "答", "再问"])
        XCTAssertEqual(Set(try archive.sessions().map(\.key.sessionID)), ["continued", "chatted"])
    }

    func testMigratedGrokSessionExtendsArchiveWithoutLosingOldMessages() throws {
        let old = ".grok/sessions/project/moved/"
        try json(old + "summary.json", ["info": ["id": "moved"], "created_at": timestamp])
        try jsonl(old + "chat_history.jsonl", [["type": "user", "content": "旧问"], ["type": "assistant", "content": "旧答"]])
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.grok, "moved"), ["旧问", "旧答"])

        let query = { (text: String) in self.grokHost("user", "<user_query>\n\(text)\n</user_query>") }
        let origin = ["origin": "migrated-from-renderer-cas"]
        // 迁移后的日志若没带上旧内容，保留归档。
        try grokHost("moved", [query("新问"), grokHost("assistant", "新答")], meta: origin,
                     files: ["grok-imported-created-at": "2026-12-20T03:00:00+00:00"])
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.grok, "moved"), ["旧问", "旧答"])
        try grokHost("moved", [query("旧问"), grokHost("assistant", "旧答"), query("新问"), grokHost("assistant", "新答")], meta: origin)
        XCTAssertEqual(try scanner.archiveChat(key(.grok, "moved"), notify: false)?.messages.count, 4)
        // 旧文件不再更新，改动它也不会覆盖迁移后的内容。
        try json(old + "summary.json", ["info": ["id": "moved"], "created_at": timestamp, "generated_title": "改名"])
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.grok, "moved"), ["旧问", "旧答", "新问", "新答"])
        XCTAssertEqual(try archive.sessions().first?.startedAt, ISO8601DateFormatter().date(from: "2026-12-20T03:00:00Z"))

        // 新日志不见了也不能退回旧文件。
        try FileManager.default.removeItem(at: root.appendingPathComponent(".grok/agent-host/projects"))
        try json(old + "summary.json", ["info": ["id": "moved"], "created_at": timestamp, "generated_title": "再改名"])
        _ = try scanner.scan()
        XCTAssertFalse(try scanner.hasChatSource(key(.grok, "moved")))
        XCTAssertEqual(try scanner.archiveChat(key(.grok, "moved"), notify: false)?.messages.count, 4)
    }

    func testGrokHostKeepsArchiveWhenLogIsDamaged() throws {
        let question = grokHost("user", "<user_query>\n问\n</user_query>")
        let more = [grokHost("user", "<user_query>\n再问\n</user_query>"), grokHost("assistant", "再答")]
        try grokHost("broken", [question, grokHost("assistant", "答")] + more)
        _ = try scanner.scan()
        let all = ["问", "答", "再问", "再答"]
        XCTAssertEqual(try texts(.grok, "broken"), all)
        // 中间的回答损坏，后面仍有效。
        let log = root.appendingPathComponent(".grok/agent-host/projects/demo/agent-transcripts/broken/broken.jsonl")
        for line in ["{损坏\n", "{}\n"] {
            try grokHost("broken", [question])
            try append(Data(line.utf8), to: log)
            for record in more { try append(JSONSerialization.data(withJSONObject: record) + Data([10]), to: log) }
            _ = try scanner.scan()
            XCTAssertEqual(try texts(.grok, "broken"), all)
        }
        // 元数据缺失时无法确认来源，同样不能变短。
        try grokHost("broken", [question])
        try FileManager.default.removeItem(at: root.appendingPathComponent(".grok/agent-host/sessions/broken/meta.json"))
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.grok, "broken"), all)
    }

    func testGrokHostKeepsClosingTagsInsidePrompt() throws {
        let prompt = "第一行\n</user_query>\n<b>第二行</b>"
        try grokHost("tags", [grokHost("user", "<user_query>\n\(prompt)\n</user_query>")])
        let skills = "\n<manually_attached_skills>\nexclude\n</manually_attached_skills>"
        try grokHost("skills", [grokHost("user", "<user_query>\n\(prompt)\n</user_query>" + skills)])
        try scanner.recordContinuation(key(.grok, "history"), from: key(.claude, "source"))
        try grokHost("history", [grokHost("user", """
            <user_query>
            <elink-history>
            旧内容
            </user_query>
            </elink-history>

            新问题
            </user_query>
            """)])
        _ = try scanner.scan()
        XCTAssertEqual(try texts(.grok, "tags"), [prompt])
        XCTAssertEqual(try texts(.grok, "skills"), [prompt])
        XCTAssertEqual(try texts(.grok, "history"), ["新问题"])
    }

    func testGrokCleansMessagesAndUpdatesSummary() throws {
        let base = ".grok/sessions/project/grok/"
        try jsonl(base + "chat_history.jsonl", [
            ["type": "system", "content": "exclude"],
            ["type": "user", "content": [["type": "text", "text": "exclude"]], "synthetic_reason": "startup"],
            ["type": "user", "content": [["type": "image", "url": "exclude"], ["type": "text", "text": "真人问题"]]],
            ["type": "user_query", "content": "再问"],
            ["type": "assistant", "content": "", "tool_calls": [["name": "exclude"]]],
            ["type": "reasoning", "content": "exclude"],
            ["type": "tool_result", "content": "exclude"],
            ["type": "assistant", "content": "回答", "tool_calls": [["name": "exclude"]]],
        ])
        let summary: [String: Any] = ["info": ["id": "grok", "cwd": "/synthetic/grok"], "generated_title": "合成标题",
                                      "created_at": timestamp, "updated_at": timestamp, "current_model_id": "grok-test"]
        try json(base + "summary.json", summary)
        XCTAssertEqual(try scanner.scan().failedSources, 0)
        XCTAssertEqual(try texts(.grok, "grok"), ["真人问题", "再问", "回答"])
        XCTAssertEqual(try archive.sessions().first?.title, "合成标题")
        var updated = summary
        updated["generated_title"] = "更新后的标题"
        try json(base + "summary.json", updated)
        XCTAssertGreaterThan(try scanner.scan().writes, 0)
        XCTAssertEqual(try archive.sessions().first?.title, "更新后的标题")
        XCTAssertEqual(try scanner.scan().writes, 0)
    }

    func testReadOnlySQLiteWithAndWithoutWAL() throws {
        let plainFile = root.appendingPathComponent("plain.sqlite")
        let seed = try database("checkpointed.sqlite")
        defer { sqlite3_close(seed) }
        try HistorySQLite.execute(seed, """
            PRAGMA journal_mode=WAL; CREATE TABLE data(value); INSERT INTO data VALUES (1);
            PRAGMA wal_checkpoint(TRUNCATE)
            """)
        try FileManager.default.copyItem(at: root.appendingPathComponent("checkpointed.sqlite"), to: plainFile)
        func read(_ file: URL) throws -> [Int64] {
            try HistorySQLite.withReader(file, external: true) { db in
                XCTAssertEqual(sqlite3_db_readonly(db, "main"), 1)
                return try HistorySQLite.query(db, "SELECT value FROM data ORDER BY value") { $0.integer(0) }
            }
        }
        func exists(_ file: URL, _ suffix: String) -> Bool {
            FileManager.default.fileExists(atPath: file.path + suffix)
        }
        XCTAssertFalse(exists(plainFile, "-wal"))
        XCTAssertEqual(try read(plainFile), [1])
        XCTAssertFalse(exists(plainFile, "-wal"))
        XCTAssertFalse(exists(plainFile, "-shm"))

        let liveFile = root.appendingPathComponent("live ?#.sqlite")
        let live = try database(liveFile.lastPathComponent)
        defer { sqlite3_close(live) }
        try HistorySQLite.execute(live, """
            PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;
            CREATE TABLE data(value); INSERT INTO data VALUES (2)
            """)
        XCTAssertTrue(exists(liveFile, "-wal"))
        XCTAssertTrue(exists(liveFile, "-shm"))
        XCTAssertEqual(try read(liveFile), [2])

        let orphan = root.appendingPathComponent("orphan.sqlite")
        try FileManager.default.copyItem(at: liveFile, to: orphan)
        try FileManager.default.copyItem(atPath: liveFile.path + "-wal", toPath: orphan.path + "-wal")
        XCTAssertThrowsError(try read(orphan))
        XCTAssertFalse(exists(orphan, "-shm"))
    }

    func testChineseAndLIKEWildcardsWithFiltersAndSequence() throws {
        try jsonl(".claude/projects/project/search.jsonl", [
            claude("search", "1", "user", "cli", "检查同步 50% A_B C\\D"),
            claude("search", "2", "assistant", "cli", "同步 50X A7B C7D"),
        ])
        try json(".gemini/tmp/project/chats/older.json", [
            "sessionId": "older", "messages": [gemini("1", "gemini", "同步")],
            "lastUpdated": "2025-01-01T00:00:00Z",
        ])
        XCTAssertEqual(try scanner.scan().failedSources, 0)
        XCTAssertEqual(try archive.sessions().map(\.key.sessionID), ["search", "older"])
        XCTAssertEqual(try archive.search("同步").map(\.message.seq), [0, 1, 0])
        XCTAssertEqual(try archive.search("同步", nodeID: "test-node", provider: .claude,
                                          projectDirectory: "/synthetic/project").map(\.session.key.sessionID), ["search", "search"])
        XCTAssertTrue(try archive.search("同步", nodeID: "other").isEmpty)
        XCTAssertTrue(try archive.search("同步", projectDirectory: "/other").isEmpty)
        for literal in ["%", "_", "\\", "50% A_B C\\D"] {
            XCTAssertEqual(try archive.search(literal).map(\.message.seq), [0])
        }
    }

    func testRealHomeArchiveWhenRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["ELINK_HISTORY_DB"], !path.isEmpty else {
            throw XCTSkip("需要设置 ELINK_HISTORY_DB")
        }
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteFileExists) }
        close(fd)

        let destination = HistoryArchive(store: UsageStore(path: path))
        let real = HistoryScanner(archive: destination, home: FileManager.default.homeDirectoryForCurrentUser, nodeID: "local")
        let started = Date()
        let first = try real.scan()
        let elapsedFirst = Date().timeIntervalSince(started)
        let next = Date()
        let second = try real.scan()
        let elapsedSecond = Date().timeIntervalSince(next)
        let sessions = try destination.sessions()
        let count = try sessions.reduce(0) { try $0 + destination.messages(for: $1.key).count }
        print("sessions=\(sessions.count) messages=\(count) first=\(elapsedFirst)s second=\(elapsedSecond)s secondWrites=\(second.writes)")
        XCTAssertEqual(first.failedSources + second.failedSources, 0)
        let prefixes = [
            "<user_info>", "<user_query>", "<command-name>", "<command-message>", "<command-args>",
            "<task-notification>", "<bash-input>", "<bash-stdout>", "<bash-stderr>", "<send_user_message_question_reply>",
        ]
        let residue = try destination.read { db in
            try prefixes.map { prefix in
                try HistorySQLite.query(db, """
                    SELECT count(*) FROM history_messages WHERE role = 'user'
                        AND instr(ltrim(text, char(9, 10, 13, 32)), ?) = 1
                    """, [.text(prefix)]) { $0.integer(0) }.first ?? 0
            }
        }
        print("userWrapperCounts=\(residue)")
        XCTAssertEqual(residue, Array(repeating: 0, count: prefixes.count))
    }

    func testRepeatedScansArchiveNewMessagesSoon() throws {
        let file = try jsonl(".claude/projects/project/live.jsonl", [
            claude("live", "1", "user", "cli", "第一问"), claude("live", "2", "assistant", "cli", "第一答")])
        let first = expectation(description: "first scan")
        first.assertForOverFulfill = false
        let started = scanner.scanResults.compactMap { $0 }.sink { _ in first.fulfill() }
        let changed = expectation(description: "首轮扫描和新消息都算本机新内容")
        changed.expectedFulfillmentCount = 2
        changed.assertForOverFulfill = false
        let changes = scanner.localChanges.sink { changed.fulfill() }
        defer { changes.cancel() }
        scanner.start(interval: 0.2)
        wait(for: [first], timeout: 10)
        started.cancel()

        let updated = expectation(description: "new message archived")
        updated.assertForOverFulfill = false
        let observer = scanner.scanResults.dropFirst().compactMap { $0 }.filter { $0.writes > 0 }.sink { _ in updated.fulfill() }
        defer { observer.cancel() }
        try append(JSONSerialization.data(withJSONObject: claude("live", "3", "user", "cli", "第二问")) + Data([10]), to: file)
        wait(for: [updated, changed], timeout: 10)
        XCTAssertEqual(try texts(.claude, "live"), ["第一问", "第一答", "第二问"])
    }

    private func key(_ provider: HistoryProvider, _ id: String) -> HistoryKey {
        HistoryKey(nodeID: "test-node", provider: provider, sessionID: id)
    }

    private func texts(_ provider: HistoryProvider, _ id: String) throws -> [String] {
        try archive.messages(for: key(provider, id)).map(\.text)
    }

    private func claude(_ session: String, _ uuid: String, _ role: String, _ entry: String,
                        _ content: Any, flags: [String: Any] = [:]) -> [String: Any] {
        let message: [String: Any] = ["role": role, "content": content, "model": "claude-test"]
        let record: [String: Any] = ["type": role, "sessionId": session, "uuid": uuid, "entrypoint": entry,
                                     "cwd": "/synthetic/project", "message": message, "timestamp": timestamp]
        return record.merging(flags) { $1 }
    }

    private func gemini(_ id: String, _ role: String, _ content: Any) -> [String: Any] {
        ["id": id, "type": role, "timestamp": timestamp, "content": content]
    }

    @discardableResult
    private func jsonl(_ path: String, _ records: [[String: Any]]) throws -> URL {
        var data = Data()
        for record in records {
            data += try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
            data.append(10)
        }
        return try write(path, data)
    }

    private func json(_ path: String, _ record: [String: Any]) throws {
        try write(path, JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]))
    }

    @discardableResult
    private func write(_ path: String, _ data: Data) throws -> URL {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        return file
    }

    private func append(_ data: Data, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    private func database(_ path: String) throws -> OpaquePointer {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        let code = sqlite3_open(file.path, &db)
        if code != SQLITE_OK {
            sqlite3_close(db)
            try HistorySQLite.check(code)
        }
        return try XCTUnwrap(db)
    }
}
