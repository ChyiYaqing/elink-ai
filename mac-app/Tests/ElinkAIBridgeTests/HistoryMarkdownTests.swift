import Foundation
import XCTest
@testable import ElinkAIBridge

final class HistoryMarkdownTests: XCTestCase {
    func testQuoteIndentedWithWideSpacesTerminates() {
        for space in ["\u{3000}", "\u{00A0}"] {
            XCTAssertEqual(HistoryMarkdown.cached("\(space)> 引用\n正文").visible, "引用\n正文")
        }
    }

    static let sample = [
        "# 同步与审阅",
        "## 待办事项",
        "中英混排：**重点**、*emphasis* 和 " + String(repeating: "\u{60}", count: 1) + "inline()" + "\u{60}" + "。",
        "",
        "- 第一层项目",
        "  - 第二层细节",
        "    1. 第三层步骤",
        "",
        "> 引用现场记录",
        "",
        "| 环节 | 状态 |",
        "| :--- | ---: |",
        "| 草稿 | 已同步 |",
        "",
        String(repeating: "\u{60}", count: 3) + "swift",
        "let value = " + String(repeating: "longIdentifier + ", count: 18) + "1",
        String(repeating: "\u{60}", count: 3),
        "",
        "[文档](https://example.test/hidden-keyword) · [本地文件](file:///tmp/demo.swift#L137) · [普通文字](custom://hidden) · ![示意图](https://example.test/image.png)",
        "",
        "<b>HTML 原文</b>；末尾 **未闭合；" + String(repeating: "\u{60}", count: 3),
        "",
        "~~~~text",
        "还在生成的未闭合代码块",
    ].joined(separator: "\n")

    func testParsesBlocksAndKeepsVisibleWords() {
        let document = HistoryMarkdown.cached(Self.sample)
        XCTAssertTrue(document === HistoryMarkdown.cached(Self.sample))
        for text in ["同步与审阅", "第二层细节", "第三层步骤", "已同步", "引用现场记录", "inline()",
                     "emphasis", "示意图", "<b>HTML 原文</b>", "未闭合", "还在生成"] {
            XCTAssertTrue(document.visible.contains(text), text)
        }
        XCTAssertFalse(document.visible.contains("image.png"))
        XCTAssertFalse(document.visible.contains("hidden-keyword"))
        XCTAssertFalse(document.excerpt("hidden-keyword").contains("]("))
        XCTAssertTrue(document.excerpt("已同步").contains("已同步"))
        XCTAssertTrue(document.blocks.contains { if case .item(2, "1.", _) = $0 { return true }; return false })
        XCTAssertTrue(document.blocks.contains { if case .table = $0 { return true }; return false })
        XCTAssertTrue(document.blocks.contains { if case .code("swift", _) = $0 { return true }; return false })
    }

    func testLongCodeAndProseHaveBalancedBlockPreviews() {
        let long = String(repeating: "中", count: 50_000)
        let code = HistoryMarkdown.cached("~~~~text\n" + long)
        if case let .code(language, body)? = code.preview().first {
            XCTAssertEqual(language, "text")
            XCTAssertEqual(body.count, 1500)
        } else { XCTFail("预览应保留代码块类型") }
        XCTAssertEqual(code.visible.count, 50_000)

        let mixed = HistoryMarkdown.cached("# heading\n\n~~~~text\n" + long)
        XCTAssertEqual(mixed.preview().map(\.visible), ["heading"])
        let prose = HistoryMarkdown.cached(long + "结尾")
        XCTAssertEqual(prose.visible, long + "结尾")
        XCTAssertEqual(prose.preview().first?.visible.count, 1500)
    }

    func testLinkPolicies() throws {
        let file = try XCTUnwrap(URL(string: "file:///tmp/synthetic.swift#L137"))
        XCTAssertEqual(HistoryMarkdown.fileTarget(file)?.path, "/tmp/synthetic.swift")
        XCTAssertNil(HistoryMarkdown.fileTarget(try XCTUnwrap(URL(string: "file://remote.example/tmp/x"))))
        let value = HistoryMarkdown.inline("[可打开](https://example.test) [普通文字](mailto:user@example.test) [拒绝](javascript:alert)")
        XCTAssertEqual(value.runs.compactMap(\.link).count, 1)
        XCTAssertTrue(String(value.characters).contains("普通文字"))
    }

    func testProjectDisambiguationAndSearchingFullPath() {
        let paths = ["/long/a/archive/工程", "/long/b/archive/工程", "/other/工程", "/misc/独立"]
        let projects = HistoryFilterOption.projects(paths)
        XCTAssertEqual(projects.map(\.id), paths)
        XCTAssertEqual(projects.map(\.suffix), ["…/a/archive", "…/b/archive", "/other", nil])
        XCTAssertEqual(projects.filter { $0.matches("/b/archive") }.map(\.id), [paths[1]])
        XCTAssertEqual(projects.filter { $0.matches("工程") }.count, 3)
    }

    func testUsageStoreDefaultCannotOpenUserDatabaseUnderXCTest() {
        let path = URL(fileURLWithPath: UsageStore.defaultPath).standardizedFileURL
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL
        guard path.path.hasPrefix(temporary.path + (temporary.path.hasSuffix("/") ? "" : "/")) else {
            XCTFail("测试用量库路径必须位于临时目录")
            return
        }
        XCTAssertEqual(UsageStore.defaultPath, UsageStore.defaultPath)
        XCTAssertEqual(UsageStore.shared.historyDatabasePath, UsageStore.defaultPath)
    }

    func testSingleLineFenceDoesNotSwallowFollowingText() {
        let document = HistoryMarkdown.cached("```let a = 1```\n\n**后文**")
        XCTAssertEqual(document.blocks.count, 2)
        guard case .prose = document.blocks[0], case .prose = document.blocks[1] else { return XCTFail("应为两段正文") }
        XCTAssertEqual(document.visible, "let a = 1\n后文")
    }
}
