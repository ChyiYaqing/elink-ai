import XCTest
@testable import ElinkAIBridge

final class HistoryTitleTests: XCTestCase {
    private func title(_ opening: String, _ stored: String? = nil) -> String {
        let flat = opening.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return HistoryTitle.display(stored ?? (flat.count > 60 ? flat.prefix(60) + "..." : flat), opening: opening)
    }

    func testSkipsSkillAndPastedPrompt() {
        XCTAssertEqual(title("$kit-codex:some-mode me in Tool at Host on \u{E0A0} main [?] via 🐍 3.12 \n➜ tool run --fast\ntool: failed\nfix it"),
                       "tool run --fast tool: failed fix it")
        XCTAssertEqual(title("app on \u{E0A0} main [$] took 5.4s\n➜ app restart"), "app restart")
        XCTAssertEqual(title("me in ~ at Host\n➜ ping host"), "ping host")
        XCTAssertEqual(title("me in ~/项目 at Host took 1m 41.3s\n➜ ping host"), "ping host")
        XCTAssertEqual(title("➜ tool\n\n出错了"), "tool 出错了")
        XCTAssertEqual(title("/kit:some-mode\n\n修复登录"), "修复登录")
    }

    func testKeepsQuestionsAndOnlyDropsUnshowableIcons() {
        XCTAssertEqual(title("启动后提示build/bin on \u{E0A0} develop [!]\n➜ ./start.sh"), "启动后提示build/bin on develop [!] ➜ ./start.sh")
        XCTAssertEqual(title("build/bin on \u{E0A0} develop 为什么启动失败？\n➜ ./start.sh"), "build/bin on develop 为什么启动失败？ ➜ ./start.sh")
        XCTAssertEqual(title("me in ~/项目 at Host Why does it fail?\n➜ ./start.sh"), "me in ~/项目 at Host Why does it fail? ➜ ./start.sh")
        XCTAssertEqual(title("me in ~/项目 at Host：为什么启动失败？\n➜ ./start.sh"), "me in ~/项目 at Host：为什么启动失败？ ➜ ./start.sh")
        XCTAssertEqual(title("/kit:some-mode"), "/kit:some-mode")
        XCTAssertEqual(title("/tmp 满了怎么办"), "/tmp 满了怎么办")
        XCTAssertEqual(title("/Users/me/a.png 看下这张图"), "/Users/me/a.png 看下这张图")
        XCTAssertEqual(title("files in src at root\nare missing"), "files in src at root are missing")
        XCTAssertEqual(title("\u{E0A0}"), "\u{E0A0}")
    }

    func testLongStoredTitleIsStillRecognized() {
        let full = "$kit-codex:some-mode " + String(repeating: "长提问", count: 1_000)
        let result = HistoryTitle.display(full, opening: String(full.prefix(2_000)))
        XCTAssertEqual(result, String(repeating: "长提问", count: 40) + "…")
    }

    func testCustomTitleIsKept() {
        XCTAssertEqual(title("修复登录", "/kit:some-mode 我的标题"), "/kit:some-mode 我的标题")
        XCTAssertEqual(HistoryTitle.display("标题", opening: nil), "标题")
    }
}
