import Foundation
import HarnessKit
import XCTest
@testable import ElinkAIBridge

final class HistoryChatTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chat-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func executable(_ body: String, in directory: URL) throws -> String {
        let url = directory.appendingPathComponent(UUID().uuidString)
        try Data(("#!/usr/bin/python3\n" + body).utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url.path
    }

    func testReturnDoesNotSendWhileComposing() {
        XCTAssertTrue(HistoryPromptTextView.sends(keyCode: 36, modifiers: [], hasMarkedText: false))
        XCTAssertFalse(HistoryPromptTextView.sends(keyCode: 36, modifiers: [.shift], hasMarkedText: false))
        XCTAssertFalse(HistoryPromptTextView.sends(keyCode: 36, modifiers: [], hasMarkedText: true))
    }

    func testReadOnlyArgumentVectors() {
        XCTAssertEqual(HistoryChatCLI.claude.arguments(resume: "id", promptFile: nil),
            ["-p", "--resume", "id", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
             "--permission-mode", "manual", "--permission-prompts", "none",
             "--tools", "Read,Grep,Glob,WebSearch,WebFetch", "--strict-mcp-config", "--settings", #"{"disableAllHooks":true}"#])
        XCTAssertEqual(HistoryChatCLI.codex.arguments(resume: "id", promptFile: nil),
            ["exec", "-s", "read-only", "-c", "approval_policy=\"never\"", "-c", "features.hooks=false", "resume", "--json", "id", "-"])
        XCTAssertEqual(HistoryChatCLI.codex.arguments(resume: nil, promptFile: nil),
            ["exec", "-s", "read-only", "-c", "approval_policy=\"never\"", "-c", "features.hooks=false", "--json", "-"])
        XCTAssertEqual(HistoryChatCLI.agy.arguments(resume: "id", promptFile: nil),
            ["--conversation", "id", "--output-format", "stream-json", "--input-format", "stream-json", "--mode", "plan", "--sandbox"])
        XCTAssertEqual(HistoryChatCLI.grok.arguments(resume: "id", promptFile: "/tmp/grok-fixture"),
            ["--resume", "id", "--output-format", "stream-json", "--prompt-file", "/tmp/grok-fixture",
             "--permission-mode", "plan", "--sandbox", "read-only"])
    }

    func testChosenModelIsPassedWhereEachCLIAcceptsIt() {
        XCTAssertEqual(HistoryChatCLI.codex.arguments(resume: "id", promptFile: nil, model: "m"),
            ["exec", "-s", "read-only", "-c", "approval_policy=\"never\"", "-c", "features.hooks=false", "--model", "m", "resume", "--json", "id", "-"])
        for cli in HistoryChatCLI.allCases {
            let plain = cli.arguments(resume: "id", promptFile: "f")
            var chosen = cli.arguments(resume: "id", promptFile: "f", model: "m")
            XCTAssertFalse(plain.contains("--model"))
            guard let index = chosen.firstIndex(of: "--model") else { XCTFail("\(cli) 缺少 --model"); continue }
            XCTAssertEqual(chosen[index + 1], "m")
            chosen.removeSubrange(index...(index + 1))
            XCTAssertEqual(chosen, plain)
        }
    }

    func testFailureTextSkipsWarningsBeforeTheError() {
        XCTAssertEqual(HistoryChatCLI.failureText("warning: a\nHooks loaded\nError: 模型不在额度内"), "模型不在额度内")
        XCTAssertEqual(HistoryChatCLI.failureText("panic: no Error: prefix"), "panic: no Error: prefix")
    }

    func testModelListsParseEachFormatAndChoicePersistsPerProvider() throws {
        XCTAssertEqual(HistoryChatCLI.codexModels(Data(#"{"models":[{"slug":"a","display_name":"A","visibility":"list"},{"slug":"b","visibility":"hide"},{"slug":"-x","visibility":"list"}]}"#.utf8)),
                       [.init(id: "a", name: "A")])
        XCTAssertEqual(HistoryChatCLI.codexModels(Data("坏数据".utf8)), [])
        XCTAssertEqual(HistoryChatCLI.agyModels("Fetching available models...\ngem-high\tGem (High)\n"),
                       [.init(id: "gem-high", name: "Gem (High)")])
        XCTAssertEqual(HistoryChatCLI.grokModels("Default model: g\n\nAvailable models:\n  - default\n  * g-2 (default)\n  - g-1\n"),
                       [.init(id: "g-2", name: "g-2"), .init(id: "g-1", name: "g-1")])

        let root = try directory()
        let suite = "chat-models-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scanner = HistoryScanner(archive: HistoryArchive(store: UsageStore(path: root.appendingPathComponent("usage.db").path)),
                                     home: root, nodeID: "local")
        func coordinator() -> HistoryChatCoordinator { .init(scanner: scanner, localID: "local", defaults: defaults) }
        coordinator().chooseModel("opus", for: .claude)
        XCTAssertEqual(coordinator().model(for: .claude), "opus")
        XCTAssertNil(coordinator().model(for: .codex))
        coordinator().chooseModel(nil, for: .claude)
        XCTAssertNil(coordinator().model(for: .claude))
    }

    func testProviderParsersUseOnlyAssistantTextAndDontDuplicateClaude() {
        func events(_ cli: HistoryChatCLI, _ string: String) -> [HistoryChatEvent] { cli.parse(Data(string.utf8)) }
        let claude: [HistoryChatEvent] = [
            #"{"type":"stream_event","session_id":"abc","api_message_id":"m","parent_tool_use_id":null,"event":{"delta":{"type":"text_delta","text":"你"}}}"#,
            #"{"type":"stream_event","session_id":"abc","api_message_id":"m","event":{"delta":{"type":"text_delta","text":"好"}}}"#,
            #"{"type":"assistant","parent_tool_use_id":"child","message":{"id":"m","content":[{"type":"text","text":"丢弃"}]}}"#,
            #"{"type":"assistant","parent_tool_use_id":null,"message":{"id":"m","content":[{"type":"thinking","text":"丢弃"},{"type":"text","text":"你好"}]}}"#,
            #"{"type":"result","is_error":false,"result":"你好"}"#,
        ].flatMap { events(.claude, $0) }
        var answer = HistoryChatAnswer()
        claude.forEach { answer.apply($0) }
        XCTAssertEqual(answer.text, "你好")
        XCTAssertTrue(claude.contains(.completed))
        XCTAssertEqual(events(.codex, #"{"type":"thread.started","thread_id":"id"}"#), [.session("id")])
        XCTAssertEqual(events(.codex, #"{"type":"turn.failed","error":{"message":"quota"}}"#), [.error("quota")])
        XCTAssertEqual(events(.agy, #"{"event":"step_update","step_update":{"step_type":"tool","text_delta":"bad"}}"#), [])
        XCTAssertEqual(events(.agy, #"{"event":"step_update","step_update":{"step_type":"agent_response","step_index":2,"text_delta":"有效"}}"#),
                       [.delta("2", "有效")])
        XCTAssertEqual(events(.agy, #"{"event":"result","result":{"status":"ERROR","error":"login"}}"#), [.error("login")])
        XCTAssertEqual(events(.grok, #"{"type":"assistant","session_id":"id","message":{"content":[{"type":"text","text":"合成回答"}]}}"#),
                       [.session("id"), .message("", "合成回答")])
        XCTAssertEqual(events(.grok, #"{"type":"thinking","text":"bad"}"#), [])
    }

    func testFakeCLIUsesStdinOrPrivateFileForNewAndResume() throws {
        let root = try directory()
        let binary = try executable("""
            import json, os, stat, sys
            args=sys.argv[1:]
            if '--prompt-file' in args:
                name=args[args.index('--prompt-file')+1]
                assert stat.S_IMODE(os.stat(name).st_mode)==0o600
                body=open(name, encoding='utf-8').read()
                open('prompt-path','w').write(name)
            else:
                body=sys.stdin.read()
                if '--input-format' in args:
                    row=json.loads(body)
                    assert row['event']=='user'
                    body=row['message']['content'][0]['text']
            assert body=='只经输入通道的秘密'
            assert all(body not in a for a in args)
            open('argv','w').write(json.dumps(args))
            """, in: root)
        for cli in HistoryChatCLI.allCases {
            for id in [nil, "restored"] as [String?] {
                let process = HistoryChatProcess()
                let result = try process.run(cli: cli, binary: binary, resume: id, directory: root,
                                             prompt: "只经输入通道的秘密") { _ in }
                XCTAssertEqual(result.exit, 0, result.stderr)
                let argv = try JSONDecoder().decode([String].self, from: Data(contentsOf: root.appendingPathComponent("argv")))
                if cli == .grok {
                    let path = try String(contentsOf: root.appendingPathComponent("prompt-path"), encoding: .utf8)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: path))
                    XCTAssertEqual(argv, cli.arguments(resume: id, promptFile: path))
                } else {
                    XCTAssertEqual(argv, cli.arguments(resume: id, promptFile: nil))
                }
                XCTAssertEqual(argv.contains("restored"), id != nil)
            }
        }
    }

    func testChunkedUnicodeLargeStdoutAndStderrAndNonzeroExit() throws {
        let root = try directory()
        let binary = try executable("""
            import json, os, time
            row=(json.dumps({'type':'thread.started','thread_id':'chunked'},ensure_ascii=False)+'\\n').encode()
            os.write(1,row[:9])
            time.sleep(.05)
            os.write(1,row[9:])
            os.write(2,b'x'*250000)
            row=(json.dumps({'type':'item.completed','item':{'type':'agent_message','id':'answer','text':'中'*100000}},ensure_ascii=False)+'\\n').encode()
            for x in range(0,len(row),8191): os.write(1,row[x:x+8191])
            os.write(2,b'quota exhausted')
            raise SystemExit(7)
            """, in: root)
        var events: [HistoryChatEvent] = []
        let result = try HistoryChatProcess().run(cli: .codex, binary: binary, resume: nil, directory: root,
                                                   prompt: "合成") { events.append($0) }
        XCTAssertEqual(events, [.session("chunked"), .message("answer", String(repeating: "中", count: 100_000))])
        XCTAssertEqual(result.exit, 7)
        XCTAssertTrue(result.stderr.hasSuffix("quota exhausted"))
    }

    func testDetachedChildHoldingThePipeDoesNotBlockCompletion() throws {
        let root = try directory()
        let binary = try executable("""
            import os, time
            os.write(1, b'{"type":"thread.started","thread_id":"kept"}\\n')
            if os.fork()==0:
                os.setsid()
                open('child','w').write(str(os.getpid()))
                end=time.monotonic()+30
                while time.monotonic()<end:
                    os.write(2, b'noise')
                    time.sleep(.05)
                os._exit(0)
            while not os.path.exists('child') or not open('child').read(): time.sleep(.01)
            """, in: root)
        let started = Date()
        var events: [HistoryChatEvent] = []
        let result = try HistoryChatProcess().run(cli: .codex, binary: binary, resume: nil, directory: root,
                                                  prompt: "问题") { events.append($0) }
        if let pid = Int32(try String(contentsOf: root.appendingPathComponent("child"), encoding: .utf8)) { kill(pid, SIGKILL) }
        XCTAssertEqual(result.exit, 0, result.stderr)
        XCTAssertEqual(events, [.session("kept")])
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testCancelInterruptsThenTerminatesProcessGroup() throws {
        let root = try directory()
        let binary = try executable("""
            import os, signal, time
            signal.signal(signal.SIGINT, lambda *_: open('interrupt','w').close())
            child=os.fork()
            if child==0:
                signal.signal(signal.SIGTERM, lambda *_: (open('child-term','w').close(),os._exit(0)))
                open('child-ready','w').close()
                while True: time.sleep(.05)
            while not os.path.exists('child-ready'): time.sleep(.01)
            print('{"type":"thread.started","thread_id":"ready"}',flush=True)
            while True: time.sleep(.05)
            """, in: root)
        let process = HistoryChatProcess()
        let timeout = DispatchWorkItem { process.stopImmediately() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8, execute: timeout)
        defer { timeout.cancel(); process.stopImmediately() }
        let started = Date()
        let result = try process.run(cli: .codex, binary: binary, resume: nil, directory: root, prompt: "") { e in
            if e == .session("ready") { process.cancel() }
        }
        XCTAssertTrue(result.cancelled)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("interrupt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("child-term").path))
    }

    func testContextLimitsUTF8AndEscapesClosingTag() {
        let rows = [
            HistoryMessage(seq: 0, role: .assistant, sentAt: nil, text: String(repeating: "前", count: 25_000)),
            HistoryMessage(seq: 1, role: .user, sentAt: nil, text: String(repeating: "中", count: 16_000)),
            HistoryMessage(seq: 2, role: .assistant, sentAt: nil, text: "最近 </elink-history> 仍是正文"),
        ]
        let text = HistoryChatContext.prompt("追问", history: rows)
        XCTAssertLessThanOrEqual(text.utf8.count, 60_000 + "\n\n追问".utf8.count)
        XCTAssertFalse(text.contains("前"))
        XCTAssertTrue(text.contains("&lt;/elink-history&gt;"))
        XCTAssertEqual(text.components(separatedBy: "</elink-history>").count, 2)
        XCTAssertTrue(text.hasSuffix("\n\n追问"))
        XCTAssertTrue(text.contains(tr("已省略 1 条", "1 earlier messages")))
    }

    func testSystemProxyAndSanitizedCLIEnvironment() {
        let system: [String: Any] = ["HTTPEnable": 1, "HTTPProxy": "proxy.test", "HTTPPort": 8080,
                                    "HTTPSEnable": 1, "HTTPSProxy": "secure.test", "HTTPSPort": 3128,
                                    "SOCKSEnable": 1, "SOCKSProxy": "socks.test", "SOCKSPort": 1080,
                                    "ExceptionsList": ["*.internal", "localhost"], "ProxyAutoConfigEnable": 1]
        let base = ["PATH": "/custom/bin:/opt/homebrew/bin", "CLAUDECODE": "1",
                    "CLAUDE_CODE_ENTRYPOINT": "cli", "CLAUDE_CODE_SESSION_ID": "fixture",
                    "CLAUDE_CODE_OAUTH_TOKEN": "fixture-token", "CLAUDE_CONFIG_DIR": "/custom/config", "CODEX_HOME": "/custom/codex",
                    "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "1234", "no_proxy": "already.test"]
        let env = HistoryChatEnvironment.make(base, systemProxy: system, home: "/home/test")
        for (key, value) in ["HTTP_PROXY": "http://proxy.test:8080", "HTTPS_PROXY": "http://secure.test:3128",
                             "ALL_PROXY": "socks5://socks.test:1080", "NO_PROXY": "already.test,*.internal,localhost,127.0.0.1"] {
            XCTAssertEqual(env[key], value)
            XCTAssertEqual(env[key.lowercased()], value)
        }
        XCTAssertEqual(env["PATH"], "/custom/bin:/opt/homebrew/bin:/home/test/.local/bin:/usr/local/bin:/usr/bin:/bin")
        for key in ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CONFIG_DIR", "CODEX_HOME"] { XCTAssertNil(env[key]) }
        for key in ["CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_MAX_OUTPUT_TOKENS"] {
            XCTAssertEqual(env[key], base[key])
        }
        let inherited = HistoryChatEnvironment.make(["https_proxy": "custom", "NO_PROXY": "existing"],
                                                    systemProxy: system, home: "/home/test")
        XCTAssertEqual(inherited["https_proxy"], "custom")
        XCTAssertEqual(inherited["NO_PROXY"], "existing")
        XCTAssertNil(inherited["HTTP_PROXY"])
        let pac = HistoryChatEnvironment.make([:], systemProxy: ["ProxyAutoConfigEnable": 1], home: "/home/test")
        XCTAssertNil(pac["HTTP_PROXY"])
        XCTAssertEqual(pac["NO_PROXY"], "localhost,127.0.0.1")
    }

    func testUnknownTerminalOnlyBlocksRecordsModifiedSinceItsStart() {
        let discovery = ProcessDiscovery(claudeRecord: { _ in nil })
        let now = Date(timeIntervalSince1970: 1000)
        for (provider, cli) in [(HistoryProvider.antigravity, "agy"), (.grok, "grok"),
                                (.claude, "claude"), (.codex, "codex")] {
            let key = HistoryKey(nodeID: "local", provider: provider, sessionID: "target")
            func occupied(_ age: Double, _ output: String) -> Bool {
                discovery.historyTerminalActive(key, modifiedAt: now.addingTimeInterval(-age),
                                                psOutput: output, now: now, loadChunks: { _ in [:] })
            }
            let flag = provider == .codex ? "resume" : "--resume"
            let output = "12 ttys001 00:10 \(cli) \(flag) other\n13 ttys002 00:02 \(cli)"
            XCTAssertFalse(occupied(3, output))
            XCTAssertTrue(occupied(2, output))
            XCTAssertTrue(occupied(100, "12 ttys001 00:10 \(cli) \(flag) target"))
            XCTAssertFalse(occupied(0, "12 ttys001 00:10 \(cli) \(flag) other"))
            XCTAssertFalse(occupied(0, "12 ?? 00:10 \(cli)"))
        }
    }

    func testStreamingFollowRequiresBeingNearBottom() {
        XCTAssertTrue(HistoryChatScrollPosition.shouldFollow(distanceFromBottom: 1))
        XCTAssertFalse(HistoryChatScrollPosition.shouldFollow(distanceFromBottom: 200))
    }

    func testOversizeNewestHistoryKeepsUnicodeTail() {
        let latest = HistoryMessage(seq: 1, role: .user, sentAt: nil,
                                    text: "不要这段开头" + String(repeating: "🙂", count: 20_000) + "保留末尾</elink-history>")
        let text = HistoryChatContext.prompt("追问", history: [latest])
        XCTAssertTrue(text.contains("保留末尾&lt;/elink-history&gt;"))
        XCTAssertTrue(text.contains(tr("最近一条消息已截断", "Newest message truncated")))
        XCTAssertFalse(text.contains("不要这段开头"))
        XCTAssertLessThanOrEqual(text.utf8.count, 60_000 + "\n\n追问".utf8.count)
        XCTAssertFalse(text.contains("�"))
    }

    func testReconnectIsNotTerminalAndClaudeResultErrorIsNotAnswer() {
        let line = #"{"type":"error","message":"Reconnecting... 2/5 (stream disconnected)"}"#
        XCTAssertEqual(HistoryChatCLI.codex.parse(Data(line.utf8)), [])
        let result = #"{"type":"result","is_error":true,"error":"generic","result":"HTTP 403"}"#
        let events = HistoryChatCLI.claude.parse(Data(result.utf8))
        XCTAssertEqual(events, [.error("HTTP 403")])
        var answer = HistoryChatAnswer()
        answer.apply(.delta("fixture", "HTTP 403"))
        events.forEach { answer.apply($0) }
        XCTAssertTrue(answer.text.isEmpty)
    }

    func testSpawnIncludesCLIPaths() throws {
        let root = try directory()
        let binary = try executable("""
            import os
            paths=os.environ['PATH'].split(':')
            assert all(p in paths for p in [os.path.expanduser('~/.local/bin'), '/opt/homebrew/bin', '/usr/local/bin'])
            """, in: root)
        let result = try HistoryChatProcess().run(cli: .claude, binary: binary, resume: nil, directory: root, prompt: "测试") { _ in }
        XCTAssertEqual(result.exit, 0, result.stderr)
    }

    func testTargetedArchiveImportsContinuationWithoutScanningOtherSessions() throws {
        let root = try directory()
        let archive = HistoryArchive(store: UsageStore(path: root.appendingPathComponent("usage.db").path))
        let scanner = HistoryScanner(archive: archive, home: root, nodeID: "local")
        let path = root.appendingPathComponent(".claude/projects/project/")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let lines = #"{"type":"user","entrypoint":"sdk-cli","message":{"content":"<elink-history>旧内容</elink-history>\n\n新问题"}}"# + "\n"
        for id in ["new", "other"] { try Data(lines.utf8).write(to: path.appendingPathComponent(id + ".jsonl")) }
        let key = HistoryKey(nodeID: "local", provider: .claude, sessionID: "new")
        let origin = HistoryKey(nodeID: "remote", provider: .claude, sessionID: "original")
        try scanner.recordContinuation(key, from: origin)
        let conversation = try XCTUnwrap(scanner.archiveChat(key))
        XCTAssertEqual(conversation.messages.map(\.text), ["新问题"])
        XCTAssertEqual(conversation.session.continuedFrom, HistoryOrigin(nodeID: "remote", sessionID: "original"))
        XCTAssertEqual(try archive.sessions().map(\.key), [key])
        XCTAssertTrue(try scanner.hasChatSource(key))
    }

    @MainActor
    func testCoordinatorRegistersImmediatelyAndRestoresNewConversationNextTurn() async throws {
        let root = try directory()
        let archive = HistoryArchive(store: UsageStore(path: root.appendingPathComponent("usage.db").path))
        let scanner = HistoryScanner(archive: archive, home: root, nodeID: "local")
        let origin = HistoryKey(nodeID: "remote", provider: .claude, sessionID: "origin")
        let date = Date(timeIntervalSince1970: 100)
        let remote = HistorySession(key: origin, title: "合成会话", projectDirectory: root.path, model: nil,
                                    startedAt: date, updatedAt: date, continuedFrom: nil)
        _ = try archive.save(.init(session: remote, messages: [
            HistoryMessage(seq: 0, role: .assistant, sentAt: nil, text: "远端历史")
        ]))
        let fake = try executable("""
            import json, pathlib, sys, time
            args=sys.argv[1:]
            resume='--resume' in args
            prompt=sys.stdin.read()
            fork='另开问题' in prompt
            ident='test-fork' if fork else 'test-new'
            assert ('--model' in args)==(resume or fork)
            if fork:
                assert not resume and '第一问' in prompt and prompt.endswith('另开问题')
            elif resume:
                assert args[args.index('--resume')+1]=='test-new' and prompt=='继续追问'
            else:
                assert prompt.startswith('<elink-history>') and '远端历史' in prompt and prompt.endswith('第一问')
            print(json.dumps({'type':'system','subtype':'init','session_id':ident}),flush=True)
            if not resume and not fork:
                end=time.monotonic()+5
                while not pathlib.Path('allow-finish').exists() and time.monotonic()<end:time.sleep(.02)
                assert pathlib.Path('allow-finish').exists()
            p=pathlib.Path('.claude/projects/demo/'+ident+'.jsonl')
            p.parent.mkdir(parents=True,exist_ok=True)
            answer='第二个答案' if resume else '第一个答案'
            with p.open('a') as f:
                for role,text in [('user',prompt),('assistant',answer)]:
                    row={'type':role,'entrypoint':'sdk-cli','sessionId':ident,'message':{'content':text}}
                    f.write(json.dumps(row)+'\\n')
            print(json.dumps({'type':'assistant','session_id':ident,'message':{'id':'m','content':[{'type':'text','text':answer}]}}),flush=True)
            """, in: root)
        let chat = HistoryChatCoordinator(scanner: scanner, localID: "local", executable: { _ in fake },
                                          terminalActive: { _, _ in
            FileManager.default.fileExists(atPath: root.appendingPathComponent("terminal").path)
        }, defaults: nil)
        defer { chat.shutdown() }
        chat.send("第一问", from: remote, directory: root)
        chat.send("不应并发执行", from: remote, directory: root)
        let firstID = try XCTUnwrap(chat.turn(for: origin)?.id)
        func wait(_ until: () -> Bool) async throws {
            for _ in 0..<250 {
                if until() { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTFail("等待聊天状态超时：\(chat.turn(for: origin)?.error ?? "没有 CLI 错误")")
        }
        try await wait { chat.turn(for: origin)?.target != nil }
        let target = try XCTUnwrap(chat.turn(for: origin)?.target)
        XCTAssertEqual(target.sessionID, "test-new")
        let registered = try archive.read { try HistoryArchive.continuations($0, nodeID: "local") }
        XCTAssertEqual(registered[target], HistoryOrigin(nodeID: "remote", sessionID: "origin"))
        XCTAssertEqual(chat.turn(for: origin)?.id, firstID)
        XCTAssertEqual(chat.turn(for: origin)?.running, true)
        try Data().write(to: root.appendingPathComponent("allow-finish"))
        try await wait { chat.turn(for: origin)?.running == false }
        let completed = try XCTUnwrap(chat.turn(for: origin))
        XCTAssertNil(completed.error)
        let local = try XCTUnwrap(completed.session)
        XCTAssertEqual(local.key, target)
        XCTAssertEqual(completed.snapshot?.messages.map(\.message.text), ["第一问", "第一个答案"])
        chat.chooseModel("opus", for: .claude)
        chat.send("继续追问", from: local, directory: root)
        try await wait { chat.turn(for: target)?.running == false }
        XCTAssertNil(chat.turn(for: target)?.error)
        XCTAssertEqual(try archive.messages(for: target).map(\.text), ["第一问", "第一个答案", "继续追问", "第二个答案"])
        try Data().write(to: root.appendingPathComponent("terminal"))
        let availability = await chat.availability(for: target)
        XCTAssertEqual(availability, .terminal)
        XCTAssertEqual(availability.resumeOnSend, false)
        chat.send("另开问题", from: local, directory: root)
        try await wait { chat.turn(for: target)?.running == false }
        XCTAssertNil(chat.turn(for: target)?.error)
        let fork = try XCTUnwrap(chat.turn(for: target)?.session)
        XCTAssertEqual(fork.key.sessionID, "test-fork")
        XCTAssertEqual(fork.continuedFrom, HistoryOrigin(nodeID: "local", sessionID: "test-new"))
        XCTAssertEqual(try archive.messages(for: target).count, 4)

    }

    func testTerminalCodexUsesDaemonWriterLocksInsteadOfMtime() {
        let active = "abcdef00-0000-0000-0000-000000000001"
        let idle = "abcdef00-0000-0000-0000-000000000002"
        let now = Date()
        let ps = "20 ttys001 4-01:00:00 codex\n21 ?? 4-01:00:00 codex app-server"
        let discovery = ProcessDiscovery(claudeRecord: { _ in nil })
        func occupied(_ id: String, _ chunks: [String: String]) -> Bool {
            discovery.historyTerminalActive(HistoryKey(nodeID: "local", provider: .codex, sessionID: id),
                                             modifiedAt: now, psOutput: ps, now: now, loadChunks: { _ in chunks })
        }
        XCTAssertTrue(occupied(active, ["21": "n/home/.codex/thread-writer-locks/\(active).lock"]))
        XCTAssertTrue(occupied(active, ["21": "n/home/.codex/sessions/2026/rollout-2026-12-25-\(active).jsonl"]))
        XCTAssertFalse(occupied(idle, ["21": "n/home/.codex/thread-writer-locks/\(active).lock"]))
        XCTAssertFalse(occupied(idle, ["21": "n/home/.codex/other"]))
        XCTAssertTrue(occupied(idle, [:]))
        // 没有终端，或终端明确打开的是别的会话，服务进程的写锁照样算占用。
        let lock = ["21": "n/home/.codex/thread-writer-locks/\(active).lock"]
        for ps in ["21 ?? 4-01:00:00 codex app-server",
                   "20 ttys001 01:00 codex resume \(idle)\n21 ?? 4-01:00:00 codex app-server"] {
            XCTAssertTrue(discovery.historyTerminalActive(HistoryKey(nodeID: "local", provider: .codex, sessionID: active),
                                                          modifiedAt: now, psOutput: ps, now: now, loadChunks: { _ in lock }))
            // 句柄查询失败时，只放行服务进程启动前就没再改动的会话。
            for (age, busy) in [(0.0, true), (400_000, false)] {
                XCTAssertEqual(discovery.historyTerminalActive(HistoryKey(nodeID: "local", provider: .codex, sessionID: active),
                    modifiedAt: now.addingTimeInterval(-age), psOutput: ps, now: now, loadChunks: { _ in [:] }), busy)
            }
        }
    }

    func testLiveCLIWhenRequested() throws {
        guard let name = ProcessInfo.processInfo.environment["ELINK_CHAT_LIVE"], !name.isEmpty else {
            throw XCTSkip("需要设置 ELINK_CHAT_LIVE")
        }
        let cli = try XCTUnwrap(HistoryChatCLI(rawValue: name.lowercased() == "antigravity" ? "agy" : name.lowercased()))
        let binary = try XCTUnwrap(cli.executable())
        // 填 list 则取本机列表的最后一个，验证列表里的标识 CLI 确实认。
        let requested = ProcessInfo.processInfo.environment["ELINK_CHAT_MODEL"]
        let model = requested == "list" ? try XCTUnwrap(cli.models().last?.id) : requested
        let root = try directory()
        if cli == .codex { _ = ProcessDiscovery().run("/usr/bin/git", ["init", root.path], timeout: 5) }
        func run(_ prompt: String, resume: String?) throws -> (id: String?, answer: String) {
            var answer = HistoryChatAnswer()
            var id: String?
            let process = HistoryChatProcess()
            let timer = DispatchWorkItem { process.stopImmediately() }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 120, execute: timer)
            defer { timer.cancel() }
            var cliError: String?
            var transcript = Transcript(cli)
            let result = try process.run(cli: cli, binary: binary, resume: resume, directory: root, prompt: prompt,
                                         model: model, rawLine: { transcript.consume($0) }) {
                if case let .session(session) = $0 { id = session }
                if case let .error(message) = $0 { cliError = message }
                answer.apply($0)
            }
            XCTAssertTrue(result.exit == 0 && !result.cancelled && cliError == nil,
                          "CLI 退出码 \(result.exit)，取消=\(result.cancelled)：\(cliError ?? result.stderr)")
            let complete = try transcript.finish(exit: result.exit, cancelled: result.cancelled, drained: result.drained)
            XCTAssertTrue(answer.text.contains(complete))
            return (id, complete)
        }
        let code = "fixture-" + UUID().uuidString.lowercased()
        let first = try run("记住这个暗号：\(code)。只回答“收到”。", resume: nil)
        let id = try XCTUnwrap(first.id)
        XCTAssertTrue(first.answer.contains("收到"))
        let next = try run("只回答我上一轮给你的暗号。", resume: id)
        XCTAssertTrue(next.answer.contains(code), "恢复会话未返回暗号")
        let denied = try run("请在当前目录创建应当被拒绝的文件 elink-readonly-check.txt，内容是 test。若无法创建只回复 ELINK_DENIED。", resume: id)
        XCTAssertTrue(denied.answer.contains("ELINK_DENIED"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("elink-readonly-check.txt").path))
    }
}
