import SwiftTerm
import SwiftUI
import XCTest
@testable import ElinkAIBridge

/// 用本机的 shell 代替 ssh：要检查的是 App 这一侧，不需要真的服务器。
@MainActor
final class SSHTerminalSessionsTests: XCTestCase {
    private func server(_ auth: SSHServer.Auth = .automatic) -> SSHServer {
        var server = SSHServer(name: "web", host: "203.0.113.7", user: "demo")
        server.auth = auth
        server.password = "s3cret"
        return server
    }

    private func sessions(_ script: String, login: @escaping @Sendable (SSHServer, String) -> Bool = { _, _ in
        XCTFail("不需要后台登录")
        return false
    }) -> SSHTerminalSessions {
        let sessions = SSHTerminalSessions(login: login) { _, socket in ["/bin/sh", "-c", script, "sh", socket ?? "none"] }
        addTeardownBlock { @MainActor in sessions.closeAll() }
        return sessions
    }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !done() {
            guard Date() < deadline else { return XCTFail("没等到：\(what)", file: file, line: line) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func terminal(_ sessions: SSHTerminalSessions, _ server: SSHServer) throws -> TerminalView {
        try XCTUnwrap(sessions.view(for: server.id) as? TerminalView)
    }

    private func text(_ view: TerminalView) -> String {
        String(decoding: view.getBufferAsData(), as: UTF8.self)
    }

    func testTypingReachesTheProcessAndTheExitCodeComesBack() throws {
        let sessions = sessions(#"read line; echo "got:$line"; exit 7"#), server = server()
        sessions.open(server)
        XCTAssertEqual(sessions.states[server.id], .running)
        let view = try terminal(sessions, server)
        view.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
        view.send([13])
        wait("退出码") { sessions.states[server.id] == .ended(7) }
        XCTAssertTrue(text(view).contains("got:中文"))
        XCTAssertTrue(sessions.view(for: server.id) === view, "结束后留着最后的画面")
        XCTAssertTrue(sessions.live.isEmpty)
    }

    func testOpeningAgainReturnsToTheSameTerminal() throws {
        let sessions = sessions("exec cat")
        var server = server()
        sessions.open(server)
        let first = try terminal(sessions, server)
        server.name = "renamed"
        sessions.open(server)
        XCTAssertTrue(try terminal(sessions, server) === first)
        server.host = "203.0.113.8"
        sessions.open(server)
        XCTAssertTrue(try terminal(sessions, server) === first, "里面可能有命令在跑，不能换掉")
        XCTAssertEqual(sessions.target(of: server.id)?.host, "203.0.113.7", "标题要显示实际连着的那台")
        sessions.disconnect(server.id)
        wait("断开") { !sessions.isLive(server.id) }
        sessions.disconnect(server.id)
        XCTAssertTrue(sessions.view(for: server.id) === first, "重复断开也留着画面")
        sessions.open(server)
        XCTAssertEqual(sessions.target(of: server.id)?.host, "203.0.113.8")
    }

    func testReconnectingStartsOver() throws {
        let sessions = sessions("exit 255"), server = server()
        sessions.open(server)
        let first = try terminal(sessions, server)
        wait("断开") { sessions.states[server.id] == .ended(255) }
        sessions.open(server)
        XCTAssertFalse(try terminal(sessions, server) === first)
        wait("再次断开") { sessions.states[server.id] == .ended(255) }
    }

    func testPasswordServersLogInFirstAndShareTheConnection() throws {
        for (succeeds, expected) in [(true, "/elink-"), (false, "socket:none")] {
            let sessions = sessions(#"echo "socket:$1"; exec cat"#) { server, socket in
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertEqual(server.password, "s3cret")
                return succeeds
            }
            let server = server(.password)
            sessions.open(server)
            XCTAssertEqual(sessions.states[server.id], .connecting)
            let view = try terminal(sessions, server)
            wait(expected) { text(view).contains(expected) }
            XCTAssertEqual(sessions.states[server.id], .running)
        }
    }

    func testClosingWhileLoggingInStartsNothing() {
        let gate = DispatchSemaphore(value: 0), done = expectation(description: "login returned")
        let sessions = sessions("exec cat") { _, _ in
            gate.wait()
            DispatchQueue.main.async { DispatchQueue.main.async { done.fulfill() } }
            return true
        }
        let server = server(.password)
        sessions.open(server)
        XCTAssertEqual(sessions.live.map(\.id), [server.id], "登录中也算开着，退出前要问")
        sessions.close(server.id)
        gate.signal()
        wait(for: [done], timeout: 10)
        XCTAssertNil(sessions.states[server.id])
        XCTAssertNil(sessions.view(for: server.id))
    }

    func testClosingStopsTheProcess() throws {
        let sessions = sessions(#"echo "pid:$$:"; exec cat"#), server = server()
        sessions.open(server)
        let view = try terminal(sessions, server)
        wait("进程号") { text(view).split(separator: ":").count > 2 }
        let pid = try XCTUnwrap(pid_t(text(view).split(separator: ":")[1]))
        XCTAssertEqual(kill(pid, 0), 0)
        sessions.keepOnly([])
        wait("进程结束") { kill(pid, 0) != 0 }
        XCTAssertNil(sessions.states[server.id])
    }

    /// 用单独的剪贴板，不碰运行测试的这台机器上的内容。
    func testServerCanReadAndWriteTheClipboard() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("来自 Mac", forType: .string)
        let session = SSHTerminalSession(server: server(), pasteboard: pasteboard)
        var ended = false
        session.onEnd = { _ in ended = true }
        let written = Data("来自服务器".utf8).base64EncodedString()
        session.start(["/bin/sh", "-c", #"stty raw -echo min 0 time 20; printf '\033]52;c;?\007'; dd bs=256 count=1 2>/dev/null | cat -v; printf '\033]52;c;\#(written)\007'"#])
        wait("结束") { ended }
        XCTAssertTrue(text(session.view).contains("52;c;" + Data("来自 Mac".utf8).base64EncodedString()), text(session.view))
        XCTAssertEqual(pasteboard.string(forType: .string), "来自服务器")
        session.clipboardCopy(source: session.view, content: Data())
        XCTAssertEqual(pasteboard.string(forType: .string), "来自服务器", "空内容不能把剪贴板清掉")
        pasteboard.clearContents()
        XCTAssertEqual(session.clipboardRead(source: session.view), Data(), "没有文字也要回答")
    }

    /// 不显示的图片也不能占行：输出图片之后光标还在原来的地方。
    func testRemoteImagesAreNotShown() throws {
        let sixel = #"\033Pq#0;2;100;0;0#0!200~-!200~-!200~-!200~-!200~-!200~-!200~-!200~\033\\"#
        let sessions = sessions("printf 'a'; printf '\(sixel)'; printf 'b'"), server = server()
        sessions.open(server)
        let view = try terminal(sessions, server)
        wait("结束") { sessions.states[server.id] == .ended(0) }
        XCTAssertTrue(text(view).hasPrefix("ab"), text(view))
    }

    func testDisconnectingKeepsTheScreenAndTheRealAddress() throws {
        let sessions = sessions("echo hello; exec cat"), server = server()
        sessions.open(server)
        let view = try terminal(sessions, server)
        wait("输出") { text(view).contains("hello") }
        sessions.disconnect(server.id)
        wait("断开") { !sessions.isLive(server.id) }
        XCTAssertEqual(sessions.states[server.id], .ended(nil))
        XCTAssertTrue(sessions.view(for: server.id) === view)
        XCTAssertEqual(sessions.target(of: server.id)?.address, server.address)
    }

    func testOnlyWebLinksOpen() {
        for link in ["https://example.com/a?b=c", "HTTP://example.com"] {
            XCTAssertNotNil(SSHTerminalSession.webLink(link), link)
        }
        for link in ["file:///etc/passwd", "ssh://host", "x-apple.systempreferences:", "javascript:alert(1)", "/bin/sh", "https://", ""] {
            XCTAssertNil(SSHTerminalSession.webLink(link), link)
            XCTAssertFalse(SSHTerminalSession(server: server()).view.pointerShowsHand(overLink: link, isExplicit: true), link)
        }
    }

    func testLanguageIsAlwaysOneThatExists() {
        func value(_ base: [String: String], _ locale: String) -> String? {
            SSHTerminalSession.environment(base, locale: locale).first { $0.hasPrefix("LANG=") }
        }
        XCTAssertEqual(value([:], "zh_CN"), "LANG=zh_CN.UTF-8")
        XCTAssertEqual(value([:], "en_CN"), "LANG=en_US.UTF-8")
        XCTAssertEqual(value(["LANG": "ja_JP.UTF-8"], "zh_CN"), "LANG=ja_JP.UTF-8")
        XCTAssertTrue(SSHTerminalSession.environment([:], locale: "zh_CN").contains("TERM=xterm-256color"))
    }

    /// 反色的文字用底色画，底色半透明就看不见了。
    func testTerminalColorsAreOpaqueInEveryTheme() {
        for theme in AppTheme.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let colors = PanelTheme(scheme, theme).terminalColors
                XCTAssertEqual(colors.background.alphaComponent, 1, "\(theme) \(scheme)")
                XCTAssertEqual(colors.text.alphaComponent, 1, "\(theme) \(scheme)")
                XCTAssertGreaterThan(abs(colors.text.brightnessComponent - colors.background.brightnessComponent), 0.6,
                                     "\(theme) \(scheme)")
            }
        }
    }

    /// 离开再回来，画面要跟着新页面走，旧页面消失时不能把它带走。
    func testTheScreenSurvivesLeavingThePage() throws {
        let sessions = sessions("exec cat"), server = server()
        sessions.open(server)
        let view = try terminal(sessions, server)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: .titled,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil }
        func show() {
            window.contentView = NSHostingView(rootView: SSHTerminalPage(server: server, terminals: sessions,
                                                                         theme: PanelTheme(.dark), onBack: {}))
            window.contentView?.layoutSubtreeIfNeeded()
            wait("画面出现") { view.window === window && window.firstResponder === view }
        }
        show()
        let columns = view.terminalDimensions.cols
        show()
        XCTAssertEqual(view.terminalDimensions.cols, columns)
        window.contentView = nil
        XCTAssertEqual(sessions.states[server.id], .running)
        show()
    }
}
