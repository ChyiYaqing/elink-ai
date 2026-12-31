import SwiftUI
import XCTest
@testable import ElinkAIBridge

extension HistoryWorkspaceModel {
    static var empty: HistoryWorkspaceModel {
        HistoryWorkspaceModel(reader: .init(list: { _, _ in Listing(allSessions: [], rows: []) },
                                            detail: { _, _ in Detail(messages: [], excerpts: [:]) }))
    }
}

final class SessionLibraryTests: XCTestCase {
    private let uuid = "0199aaaa-bbbb-7ccc-8ddd-eeeeffff0001"

    private func live(_ path: String, _ kind: AgentKind = .claude, thread: String = "", device: String? = nil,
                      antigravity: Bool = false, prompt: String = "", project: String? = nil) -> AgentSession {
        var session = AgentSession(id: device.map { "cloud:\($0)\0\(path)" } ?? path, kind: kind, title: "", snippet: "",
                                   model: "", lastModified: Date())
        session.threadID = thread
        session.isAntigravity = antigravity
        session.remoteDevice = device
        session.prompt = prompt
        session.projectDirectory = project
        return session
    }

    private func saved(_ id: String, _ provider: HistoryProvider = .claude, device: String = "local") -> HistorySession {
        HistorySession(key: HistoryKey(nodeID: device, provider: provider, sessionID: id), title: id, projectDirectory: "/demo/atlas",
                       model: nil, startedAt: Date(), updatedAt: Date(), continuedFrom: nil)
    }

    private func library(_ recent: [AgentSession], _ sessions: [HistorySession], rows: [HistoryWorkspaceModel.Row]? = nil,
                         filter: HistoryWorkspaceModel.Filter = .init(), keyword: String = "") -> SessionLibrary {
        SessionLibrary(recent: recent, localID: "local", sessions: sessions, rows: rows ?? sessions.map { .init(session: $0) },
                       filter: filter, keyword: keyword)
    }

    func testEachAgentMapsToItsSavedConversation() {
        func key(_ session: AgentSession) -> HistoryKey? { session.historyKey(localID: "local") }
        let rollout = "/h/.codex/sessions/2026/12/31/rollout-2026-12-31T10-00-00-\(uuid).jsonl"
        let brain = "/h/.gemini/antigravity-cli/brain/conv/.system_generated/logs/transcript.jsonl"
        let chat = "/h/.gemini/tmp/project/chats/session-2026-12-31T10-00-0199aaaa.jsonl"
        XCTAssertEqual(key(live("/h/.claude/projects/p/\(uuid).jsonl")), saved(uuid).key)
        XCTAssertEqual(key(live("/h/a/\(uuid)/\(uuid).jsonl", .grok)), saved(uuid, .grok).key)
        XCTAssertEqual(key(live(rollout, .codex, thread: "thread")), saved("thread", .codex).key)
        XCTAssertEqual(key(live(rollout, .codex, thread: rollout)), saved(uuid, .codex).key, "读不到线程编号时用文件名")
        XCTAssertEqual(key(live(brain, .gemini, thread: "conv", antigravity: true)), saved("conv", .antigravity).key)
        XCTAssertEqual(key(live(chat, .gemini, thread: "gemini-id")), saved("gemini-id", .gemini).key)

        XCTAssertEqual(key(live("/h/.claude/projects/p/\(uuid).jsonl", device: "mini")), saved(uuid, device: "mini").key)
        XCTAssertEqual(key(live(rollout, .codex, device: "mini")), saved(uuid, .codex, device: "mini").key)
        XCTAssertEqual(key(live(brain, .gemini, device: "mini", antigravity: true)), saved("conv", .antigravity, device: "mini").key)
        XCTAssertNil(key(live(chat, .gemini, device: "mini")), "旧版本的设备没有传 Gemini 的编号")
        XCTAssertNil(key(live("aGFzaGVk", device: "mini")), "过长的路径只有哈希")
        XCTAssertNil(key(live("/h/rollout-short.jsonl", .codex, device: "mini")))
    }

    func testSyncedSessionCarriesItsConversationID() throws {
        func synced(_ session: AgentSession, dropID: Bool = false) throws -> AgentSession {
            let snapshot = ClusterSessionSnapshot(nodeID: "mini", nodeName: "mini", slot: 0, observedAt: Date(),
                                                  session: SyncedSession(session, parentID: nil))
            var data = try ClusterCrypto.encoder.encode(snapshot)
            if dropID {
                var root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                var value = try XCTUnwrap(root["session"] as? [String: Any])
                XCTAssertNotNil(value.removeValue(forKey: "sessionID"))
                root["session"] = value
                data = try JSONSerialization.data(withJSONObject: root)
            }
            return try XCTUnwrap(ClusterSessionSnapshot.roots([ClusterCrypto.decoder.decode(ClusterSessionSnapshot.self, from: data)]).first)
        }
        let long = "/" + String(repeating: "d", count: 300) + "/"
        let gemini = live("/h/.gemini/tmp/project/chats/session-1.jsonl", .gemini, thread: "gemini-id")
        let cases: [(AgentSession, HistorySession)] = [
            (gemini, saved("gemini-id", .gemini, device: "mini")),
            (live(long + "\(uuid).jsonl"), saved(uuid, device: "mini")),
            (live(long + "\(uuid).jsonl", .grok), saved(uuid, .grok, device: "mini")),
            (live(long + "rollout-\(uuid).jsonl", .codex, thread: "thread"), saved("thread", .codex, device: "mini")),
            (live(long + "brain/conv/.system_generated/logs/transcript.jsonl", .gemini, antigravity: true),
             saved("conv", .antigravity, device: "mini")),
        ]
        for (session, conversation) in cases {
            let remote = try synced(session)
            XCTAssertEqual(remote.historyKey(localID: "local"), conversation.key)
            let result = library([remote], [conversation])
            XCTAssertEqual(result.recent.count, 1)
            XCTAssertTrue(result.history.isEmpty, "其他设备的会话也只出现一次")
        }
        XCTAssertNil(try synced(gemini, dropID: true).historyKey(localID: "local"), "旧版本传来的内容照常读取")
        XCTAssertNil(SyncedSession(live("/p/a.jsonl", .gemini, thread: String(repeating: "x", count: 257)), parentID: nil).sessionID)
    }

    func testSavedRecentSessionIsListedOnce() {
        var root = live("/p/a.jsonl")
        root.children = [live("/p/child.jsonl")]
        let result = library([root, live("/p/new.jsonl")], [saved("a"), saved("child"), saved("old"), saved("a", device: "mini")])
        XCTAssertEqual(result.recent.map(\.id), ["/p/a.jsonl", "/p/new.jsonl"])
        XCTAssertEqual(result.history.map(\.id), [saved("old").key, saved("a", device: "mini").key], "别的设备上同编号的会话不合并")
        XCTAssertEqual(result.total, 4, "还没保存的会话也计入总数，子代理跟着所属会话")
    }

    func testSearchAndFiltersCoverBothParts() {
        let sessions = [saved("a"), saved("b"), saved("old", .codex)]
        let recent = [live("/p/a.jsonl"), live("/p/b.jsonl"), live("/p/new.jsonl", prompt: "修复 Sync 重试", project: "/demo/new"),
                      live("/p/r.jsonl", .grok, device: "mini")]
        let hit = HistoryWorkspaceModel.Row(session: sessions[0], hits: 2, snippet: "sync")
        let found = library(recent, sessions, rows: [hit, .init(session: sessions[2], hits: 1)], keyword: "sync")
        XCTAssertEqual(found.recent.map(\.id), ["/p/a.jsonl", "/p/new.jsonl"], "命中已保存的内容，或还没保存但提问里有")
        XCTAssertEqual(found.recent.map { $0.hits[$0.id]?.hits }, [2, nil])
        XCTAssertEqual(found.history.map(\.id), [sessions[2].key])

        func ids(_ filter: HistoryWorkspaceModel.Filter) -> [String] {
            library(recent, sessions, rows: [], filter: filter).recent.map(\.session.historyID)
        }
        XCTAssertEqual(ids(.init(provider: .grok)), ["r"])
        XCTAssertEqual(ids(.init(nodeID: "mini")), ["r"])
        XCTAssertEqual(ids(.init(project: "/demo/new")), ["new"])
        XCTAssertEqual(ids(.init(project: "/demo/atlas")), ["a", "b"])
    }

    func testMatchingSubagentKeepsItsGroup() {
        let sessions = [saved("child")]
        var root = live("/p/root.jsonl", project: "/demo/root")
        root.children = [live("/p/child.jsonl"), live("/p/fresh.jsonl", prompt: "重试 upload")]
        let hit = HistoryWorkspaceModel.Row(session: sessions[0], hits: 3, snippet: "sync")
        let archived = library([root], sessions, rows: [hit], keyword: "sync")
        XCTAssertEqual(archived.recent.first?.hits["/p/child.jsonl"]?.hits, 3, "子代理的命中可以直接打开")
        XCTAssertEqual(archived.recent.map(\.childMatched), [true])
        XCTAssertEqual(library([root], sessions, rows: [], keyword: "UPLOAD").recent.map(\.childMatched), [true], "还没保存的子代理也能搜到")
        XCTAssertEqual(library([root], sessions, filter: .init(project: "/demo/atlas")).recent.map(\.childMatched), [true])
        XCTAssertEqual(library([root], sessions).recent.map(\.childMatched), [false], "没有搜索和筛选时保持折叠")
        XCTAssertEqual(archived.total, 1)
        XCTAssertEqual(archived.all.compactMap(\.projectDirectory), ["/demo/root", "/demo/atlas"], "筛选面板也列出子代理的项目")
    }

    @MainActor
    func testConversationStaysOpenWhenSearchMissesOrHistoryFails() async {
        struct Failure: Error {}
        var queries: [String] = []
        let sessions = [saved("a"), saved("b")]
        let history = HistoryWorkspaceModel(reader: .init(list: { keyword, _ in
            if keyword == "fail" { throw Failure() }
            return .init(allSessions: sessions, rows: keyword.isEmpty ? sessions.map { .init(session: $0) } : [])
        }, detail: { _, keyword in
            queries.append(keyword)
            return .init(messages: [], excerpts: [:])
        }), debounceNanoseconds: 0)
        history.refresh()
        await history.listTask?.value
        history.navigate(to: sessions[0].key)
        history.searchText = "live only"
        await history.listTask?.value
        XCTAssertEqual(history.selectedSession?.key, sessions[0].key)
        history.navigate(to: sessions[1].key)
        XCTAssertEqual(history.selectedSession?.key, sessions[1].key, "不在搜索结果里也能打开")

        history.searchText = "fail"
        await history.listTask?.value
        let recent = [live("/p/x.jsonl", prompt: "fail here"), live("/p/y.jsonl")]
        let result = history.library(recent: recent, localID: "local")
        XCTAssertEqual(result.recent.map(\.id), ["/p/x.jsonl"], "历史读不出来时近期会话仍按新搜索词过滤")
        XCTAssertTrue(result.history.isEmpty)
        XCTAssertEqual(history.emptyState, .unavailable)
        await history.detailTask?.value
        XCTAssertEqual(queries.last, "fail", "右侧的命中也换成新搜索词")
    }

    @MainActor
    func testRouteChoosesActivityOrConversation() async {
        let sessions = [saved("a"), saved("old")]
        let history = HistoryWorkspaceModel(reader: .init(list: { _, _ in
            .init(allSessions: sessions, rows: sessions.map { .init(session: $0) })
        }, detail: { _, _ in .init(messages: [], excerpts: [:]) }))
        history.refresh()
        await history.listTask?.value
        let panel = PanelModel()
        panel.agentSessions = [live("/p/new.jsonl"), live("/p/a.jsonl")]
        let window = MainWindowModel(destination: .init(section: .sessions))
        let view = SessionsWorkspaceView(model: panel, windowModel: window, history: history, theme: PanelTheme(.light),
                                         localID: "local", localName: "", nodes: [])
        func check(_ session: String?, _ key: String?, _ conversation: Bool, _ message: String, line: UInt = #line) {
            let current = view.current
            XCTAssertEqual(current.session?.id, session.map { "/p/\($0).jsonl" }, message, line: line)
            XCTAssertEqual(current.key?.sessionID, key, message, line: line)
            XCTAssertEqual(current.showsConversation, conversation, message, line: line)
        }
        check("new", nil, false, "默认选第一个近期会话，没保存就没有对话可切")
        view.select(panel.agentSessions[1])
        check("a", "a", false, "先看实时过程")
        window.navigate(to: .init(section: .sessions, historyKey: sessions[0].key))
        check("a", "a", true, "切到对话，左侧仍选中同一个会话")
        window.navigate(to: .init(section: .sessions, historyKey: sessions[1].key))
        check(nil, "old", true, "更早的会话直接看对话")
        view.select(panel.agentSessions[1])
        panel.agentSessions.removeLast()
        check(nil, "a", true, "近期会话过期后接着显示它的对话")
        panel.agentSessionsEnabled = false
        window.navigate(to: .init(section: .sessions))
        check(nil, nil, false, "关闭监控后没有默认选中")
    }

    @MainActor
    func testOpeningSavedConversationLoadsItAndContinuingFollowsTheNewOne() async throws {
        let sessions = [saved("old", device: "mini"), saved("next")]
        let history = HistoryWorkspaceModel(reader: .init(list: { _, _ in
            .init(allSessions: sessions, rows: sessions.map { .init(session: $0) })
        }, detail: { _, _ in .init(messages: [], excerpts: [:]) }), debounceNanoseconds: 0)
        let panel = PanelModel()
        panel.agentSessions = [live("/p/new.jsonl")]
        let window = MainWindowModel(destination: .init(section: .sessions, historyKey: sessions[0].key))
        let host = NSHostingView(rootView: SessionsWorkspaceView(
            model: panel, windowModel: window, history: history, theme: PanelTheme(.light), localID: "local", localName: "", nodes: []))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
        func settle() async {
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                await history.listTask?.value
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        await settle()
        XCTAssertEqual(history.selected, sessions[0].key, "路由里的对话在列表读完后打开")

        history.adoptChat(sessions[1], detail: .init(messages: [], excerpts: [:]), replacing: sessions[0].key)
        await settle()
        XCTAssertEqual(window.destination.historyKey, sessions[1].key, "续聊生成新会话后路由跟过去")
        XCTAssertEqual(history.selected, sessions[1].key)

        for _ in 0..<2 {
            window.navigate(to: .init(section: .sessions, sessionID: "/p/new.jsonl"))
            await settle()
            XCTAssertEqual(window.destination.historyKey?.sessionID, "new", "从总览进来的路由补上对话标识，重复打开也一样")
        }
        XCTAssertEqual(window.destination.sessionID, "/p/new.jsonl")

        let direct = MainWindowModel(destination: .init(section: .sessions, sessionID: "/p/new.jsonl"))
        let opened = NSHostingView(rootView: SessionsWorkspaceView(
            model: panel, windowModel: direct, history: history, theme: PanelTheme(.light), localID: "local", localName: "", nodes: []))
        opened.frame = host.frame
        for _ in 0..<5 {
            opened.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(direct.destination.historyKey?.sessionID, "new", "页面直接打开这个会话时也补上")
    }
}

private extension AgentSession {
    var historyID: String { URL(fileURLWithPath: id).deletingPathExtension().lastPathComponent }
}
