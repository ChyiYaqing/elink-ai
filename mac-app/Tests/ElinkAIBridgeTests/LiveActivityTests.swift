import SwiftUI
import XCTest
@testable import ElinkAIBridge

final class LiveActivityTests: XCTestCase {
    private func user(_ text: String) -> TranscriptEntry { .init(id: "", role: .user, title: "", text: text) }
    private func ai(_ text: String) -> TranscriptEntry { .init(id: "", role: .assistant, title: "", text: text) }
    private func tool(_ name: String) -> TranscriptEntry { .init(id: name, role: .tool, title: name, text: name) }

    private func saved(_ rows: (HistoryMessage.Role, String)...) -> [HistoryMessage] {
        rows.enumerated().map { HistoryMessage(seq: $0.offset, role: $0.element.0, sentAt: nil, text: $0.element.1) }
    }

    private func merge(_ entries: [TranscriptEntry], _ messages: [HistoryMessage]) -> LiveActivity.Merged {
        LiveActivity.merge(LiveActivity.extend([], with: entries), into: messages)
    }

    private func attached(_ merged: LiveActivity.Merged) -> [Int: [String]] { merged.attached.mapValues { $0.map(\.entry.title) } }

    private func tail(_ merged: LiveActivity.Merged) -> [String] {
        merged.tail.map { chunk in
            switch chunk {
            case let .message(item): return item.entry.text
            case let .tools(items): return "[" + items.map(\.entry.title).joined(separator: ",") + "]"
            }
        }
    }

    func testToolsAttachToTheirMessageAndNewContentFollows() {
        let messages = saved((.user, "旧问题"), (.assistant, "旧回答"), (.user, "问题"), (.assistant, "先看代码"))
        let merged = merge([tool("Old"), user("问题"), tool("Read"), ai("先看代码\n"), tool("Edit"), tool("Bash"),
                            ai("改好了"), tool("Test")], messages)
        XCTAssertEqual(attached(merged), [1: ["Old"], 2: ["Read"], 3: ["Edit", "Bash"]])
        XCTAssertEqual(tail(merged), ["改好了", "[Test]"])
        XCTAssertFalse(merged.separated)
    }

    func testRepeatedShortMessagesUseTheirContext() {
        let messages = saved((.user, "继续"), (.assistant, "第一步完成"), (.user, "继续"), (.assistant, "第二步完成"))
        let merged = merge([ai("第一步完成"), user("继续"), tool("Bash"), ai("第二步完成"), user("继续"), tool("Read")], messages)
        XCTAssertEqual(attached(merged), [2: ["Bash"]])
        XCTAssertEqual(tail(merged), ["继续", "[Read]"], "还没保存的同一句话不能当成已经保存")

        let again = merge([user("问题"), ai("继续处理"), tool("Edit"), ai("继续处理")], saved((.user, "问题"), (.assistant, "继续处理")))
        XCTAssertEqual(attached(again), [1: ["Edit"]])
        XCTAssertEqual(tail(again), ["继续处理"], "分不清时保留较新的一条")
    }

    func testLongTextMatchesByItsBeginning() {
        let long = String(repeating: "很长的回答", count: 200)
        let merged = merge([user("问题"), ai(String(long.prefix(600)) + "…"), tool("Bash")], saved((.user, "问题"), (.assistant, long)))
        XCTAssertEqual(attached(merged), [1: ["Bash"]])
        XCTAssertEqual(tail(merged), [])
    }

    func testMismatchesNeitherRepeatNorDropContent() {
        let messages = saved((.user, "问题"), (.assistant, "整理过的回答"))
        let skipped = merge([user("问题"), user("自动加入的说明"), ai("整理过的回答"), tool("Bash")], messages)
        XCTAssertEqual(tail(skipped), [], "归档略过的内容不显示")
        XCTAssertEqual(attached(skipped), [1: ["Bash"]])
        let reworded = merge([user("问题"), ai("原样回答"), user("新问题")], messages)
        XCTAssertEqual(tail(reworded), ["新问题"], "正文整理得不一样时按顺序对应，不重复显示")

        let parts = merge([user("问题"), ai("第一段"), ai("第二段"), tool("Bash")], saved((.user, "问题"), (.assistant, "第一段第二段")))
        XCTAssertEqual(tail(parts), [], "归档把几段拼成一条，不重复显示")
        XCTAssertEqual(attached(parts), [1: ["Bash"]])
        let first = String(repeating: "长段落", count: 300)
        let cut = merge([user("问题"), ai(String(first.prefix(600)) + "…"), ai("第二段"), tool("Bash")],
                        saved((.user, "问题"), (.assistant, first + "第二段")))
        XCTAssertEqual(tail(cut), [], "第一段被截短时也一样")
        XCTAssertEqual(attached(cut), [1: ["Bash"]])
        let twice = merge([user("问题"), user("继续"), user("继续")], saved((.user, "问题"), (.user, "继续")))
        XCTAssertEqual(tail(twice), ["继续"], "连着发两次同一句话，第二句还没保存")
        let early = merge([tool("Lost"), ai("没有保存的旧消息"), tool("Read"), user("问题")], saved((.user, "更早"), (.user, "问题")))
        XCTAssertEqual(attached(early), [0: ["Read"]], "找不到归属的旧调用不乱挂")

        let unrelated = merge([tool("Read"), user("别的问题"), ai("别的回答")], messages)
        XCTAssertTrue(unrelated.separated)
        XCTAssertEqual(tail(unrelated), ["[Read]", "别的问题", "别的回答"])

        let working = merge([tool("Read"), tool("Bash")], messages)
        XCTAssertFalse(working.separated)
        XCTAssertEqual(attached(working), [1: ["Read", "Bash"]], "窗口里只剩工具调用时接在最后一条后面")
        XCTAssertEqual(tail(merge([user("问题"), tool("Read")], [])), ["问题", "[Read]"])
        XCTAssertEqual(merge([], messages), .init())
    }

    func testMovingWindowKeepsEarlierContentAndIdentity() {
        let first = [user("问题"), tool("A"), tool("B"), ai("写")]
        var items = LiveActivity.extend([], with: first)
        items = LiveActivity.extend(items, with: [tool("B"), ai("写完了"), tool("C")])
        XCTAssertEqual(items.map(\.entry.text), ["问题", "A", "B", "写完了", "C"], "移出窗口的内容还在，变长的最后一条更新")
        XCTAssertEqual(items.map(\.id), [0, 1, 2, 3, 4])
        items = LiveActivity.extend(items, with: [tool("C"), tool("E"), tool("F")])
        XCTAssertEqual(items.map(\.entry.text), ["问题", "A", "B", "写完了", "C", "E", "F"], "只重叠一条也接得上")
        let repeated = TranscriptEntry(id: "other", role: .tool, title: "F", text: "F")
        XCTAssertEqual(LiveActivity.extend(items, with: [repeated, tool("G")]).map(\.entry.text), ["F", "G"], "摘要相同但不是同一次调用")
        let renumbered = TranscriptEntry(id: "E#1", role: .tool, title: "E", text: "E")
        XCTAssertEqual(LiveActivity.extend(items, with: [renumbered, tool("F"), tool("E")]).count, 8, "恢复会话后旧调用换了编号也接得上")
        items = LiveActivity.extend(items, with: [user("全新"), tool("D")])
        XCTAssertEqual(items.map(\.entry.text), ["全新", "D"], "接不上时不拼在一起")
        XCTAssertEqual(items.first?.id, 7)
    }

    func testUpdateOnlyRecomputesWhenContentChanges() {
        var session = AgentSession(id: "one", kind: .claude, title: "", snippet: "", model: "", lastModified: Date())
        session.transcript = [user("问题"), tool("Read")]
        let detail = HistoryWorkspaceModel.Detail(messages: saved((.user, "问题")), excerpts: [:])
        let activity = LiveActivity()
        XCTAssertEqual(attached(activity.update(session, detail: detail.id, messages: detail.messages[...])), [0: ["Read"]])
        let version = activity.version
        _ = activity.update(session, detail: detail.id, messages: detail.messages[...])
        XCTAssertEqual(activity.version, version)
        XCTAssertEqual(activity.update(nil, detail: detail.id, messages: detail.messages[...]), .init())
        XCTAssertGreaterThan(activity.version, version)
    }

    /// 页面上实际走一遍：正文来自归档，工具折叠，会话更新时停在末尾就跟着走，往上翻了就不动。
    @MainActor
    func testRecentSessionShowsSavedConversationAndFollowsNewContent() async throws {
        let key = HistoryKey(nodeID: "local", provider: .claude, sessionID: "a")
        let messages = saved(contentsOf: 30)
        let record = HistorySession(key: key, title: "a", projectDirectory: nil, model: nil, startedAt: Date(), updatedAt: Date(),
                                    continuedFrom: nil)
        let history = HistoryWorkspaceModel(reader: .init(list: { _, _ in .init(allSessions: [record], rows: [.init(session: record)]) },
                                                          detail: { _, _ in .init(messages: messages, excerpts: [:]) }),
                                            debounceNanoseconds: 0)
        history.refresh()
        await history.listTask?.value
        var live = AgentSession(id: "/p/a.jsonl", kind: .claude, title: "", snippet: "", model: "", lastModified: Date())
        live.isLive = true
        live.transcript = [ai(messages[29].text), tool("Read")]
        let panel = PanelModel()
        panel.agentSessions = [live]
        let host = NSHostingView(rootView: SessionsWorkspaceView(
            model: panel, windowModel: MainWindowModel(destination: .init(section: .sessions)), history: history,
            theme: PanelTheme(.light), localID: "local", localName: "", nodes: []))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        func settle() async {
            for _ in 0..<12 {
                host.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        func scroll() throws -> NSScrollView {
            func find(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(find) }
            return try XCTUnwrap(find(host).filter { $0.convert($0.bounds, to: host).minX > 250 }
                .max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
        }
        func below() throws -> CGFloat {
            let view = try scroll()
            return (view.documentView?.bounds.height ?? 0) - view.documentVisibleRect.maxY
        }
        await settle()
        XCTAssertEqual(history.selected, key, "近期会话直接带出已保存的对话")
        XCTAssertGreaterThan(try scroll().documentView?.bounds.height ?? 0, 1_000, "能看到完整的对话")
        XCTAssertLessThanOrEqual(try below(), 40, "打开时在末尾")

        for step in 0..<3 {
            live.transcript.append(ai("新的进展 \(step) " + String(repeating: "内容 ", count: 120)))
            panel.agentSessions = [live]
            await settle()
            XCTAssertLessThanOrEqual(try below(), 40, "停在末尾时跟着新内容走")
        }

        let view = try scroll()
        view.contentView.scroll(to: NSPoint(x: 0, y: view.documentVisibleRect.minY - 400))
        view.reflectScrolledClipView(view.contentView)
        await settle()
        let top = view.documentVisibleRect.minY
        live.transcript.append(ai("又一条 " + String(repeating: "内容 ", count: 120)))
        panel.agentSessions = [live]
        await settle()
        XCTAssertEqual(try scroll().documentVisibleRect.minY, top, accuracy: 2, "往上翻看时不动")
    }

    private func saved(contentsOf count: Int) -> [HistoryMessage] {
        (0..<count).map { HistoryMessage(seq: $0, role: $0.isMultiple(of: 2) ? .user : .assistant, sentAt: nil,
                                         text: "第 \($0) 条 " + String(repeating: "正文 ", count: 60)) }
    }
}
