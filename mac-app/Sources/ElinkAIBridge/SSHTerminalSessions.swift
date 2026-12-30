import AppKit
import Combine
import SwiftTerm
import SwiftUI

/// App 里开着的 SSH 终端，每台服务器最多一个。
///
/// 页面只负责显示：切到别的页面或关掉窗口，终端照样在后台运行，回来还是原来的画面。
@MainActor
final class SSHTerminalSessions: ObservableObject {
    enum State: Equatable {
        /// 正在后台用保存的密码或口令登录
        case connecting
        /// ssh 正在运行。它可能还在终端里问用户问题，所以不等于已经登录
        case running
        /// ssh 已退出；被信号结束或没能启动时没有退出码
        case ended(Int32?)
    }

    /// 按服务器 id
    @Published private(set) var states: [String: State] = [:]
    private var sessions: [String: SSHTerminalSession] = [:]

    private let login: @Sendable (SSHServer, String) -> Bool
    private let command: @Sendable (SSHServer, String?) -> [String]

    /// `login` 在后台登录并把连接留在给定的套接字上；`command` 是终端里运行的程序和参数。
    nonisolated init(login: @escaping @Sendable (SSHServer, String) -> Bool = {
        SSHConnection().share($0, at: $1, timeout: 15)
    }, command: @escaping @Sendable (SSHServer, String?) -> [String] = {
        ["/usr/bin/ssh"] + SSHTerminal.arguments(for: $0, sharing: $1)
    }) {
        self.login = login
        self.command = command
    }

    /// 还没结束的终端所属的服务器
    var live: [SSHServer] {
        sessions.values.map(\.server).filter { isLive($0.id) }.sorted { $0.name < $1.name }
    }

    func isLive(_ id: String) -> Bool {
        switch states[id] {
        case .connecting, .running: return true
        case .ended, nil: return false
        }
    }

    func view(for id: String) -> NSView? { sessions[id]?.view }

    func apply(_ theme: PanelTheme, to id: String) { sessions[id]?.apply(theme) }

    /// 已经开着就接着用，即使地址在这期间改过：里面可能有命令在跑。断开后重连才用新地址。
    func open(_ server: SSHServer) {
        guard !isLive(server.id) else { return }
        close(server.id)

        let session = SSHTerminalSession(server: server)
        session.onEnd = { [weak self, weak session] code in
            guard let self, let session, self.sessions[server.id] === session else { return }
            self.states[server.id] = .ended(code)
        }
        sessions[server.id] = session
        guard server.auth == .password || (server.auth == .key && !server.passphrase.isEmpty) else {
            return start(session, sharing: nil)
        }
        states[server.id] = .connecting
        // 系统给每个用户的临时目录只有本人能进。名字要短，套接字的路径不能超过 104 字节
        let socket = FileManager.default.temporaryDirectory
            .appendingPathComponent("elink-\(UUID().uuidString.prefix(8))").path
        DispatchQueue.global(qos: .userInitiated).async { [login, weak self, weak session] in
            let shared = login(server, socket)
            DispatchQueue.main.async {
                // 等待期间可能已经关掉或重开
                guard let self, let session, self.sessions[server.id] === session else { return }
                // 没登录成功也照样打开，由 ssh 在终端里问
                self.start(session, sharing: shared ? socket : nil)
            }
        }
    }

    /// 实际连着的那台。列表里的地址可能已经在别的设备上改过。
    func target(of id: String) -> SSHServer? { sessions[id]?.server }

    /// 用户主动断开：停掉 ssh，留下画面。还没登录完的没有画面可留，直接关掉。
    func disconnect(_ id: String) {
        if states[id] == .connecting { return close(id) }
        sessions[id]?.terminate()
    }

    func close(_ id: String) {
        sessions.removeValue(forKey: id)?.terminate()
        states[id] = nil
    }

    func closeAll() { keepOnly([]) }

    func keepOnly(_ ids: Set<String>) {
        for id in sessions.keys where !ids.contains(id) { close(id) }
    }

    private func start(_ session: SSHTerminalSession, sharing socket: String?) {
        states[session.server.id] = .running
        session.start(command(session.server, socket))
    }
}

/// 一个终端：画面，加上在它里面运行的 ssh。
///
/// 链接和图片不信任服务器的输出；剪贴板则允许它读写，tmux、vim 里的复制粘贴才能与这台 Mac 相通。
@MainActor
final class SSHTerminalSession {
    let server: SSHServer
    let view: TerminalView
    var onEnd: (Int32?) -> Void = { _ in }
    private var process: LocalProcess?
    private let pasteboard: NSPasteboard

    init(server: SSHServer, pasteboard: NSPasteboard = .general) {
        self.server = server
        self.pasteboard = pasteboard
        view = RemoteTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500),
                            font: .monospacedSystemFont(ofSize: 12, weight: .regular), options: Self.options)
        view.terminalDelegate = self
        view.linkReporting = .implicit
    }

    private static let options: TerminalOptions = {
        var images = InlineImageConfiguration()
        images.maximumPixelDimension = 0
        images.maximumDecodedBytes = 0
        // Sixel 不看上面两项
        images.maximumDisplayDimension = 0
        images.maximumDisplayRows = 0
        return TerminalOptions(
            scrollback: 10_000,
            // 不显示图片，也就不会按远端的要求去读本机文件或占用大量内存
            enableSixelReported: false,
            kittyGraphics: KittyGraphicsConfiguration(storageLimitBytesPerScreen: 0, localMediaPolicy: []),
            inlineImages: images,
            maximumOscBytes: 1 << 20,
            enableRectangularAreaChecksum: false)
    }()

    func apply(_ theme: PanelTheme) {
        let colors = theme.terminalColors
        view.nativeForegroundColor = colors.text
        view.nativeBackgroundColor = colors.background
        view.caretColor = NSColor(theme.controlAccent)
        view.selectedTextBackgroundColor = NSColor(theme.controlAccent).withAlphaComponent(0.3)
        // 程序选的颜色大多按纯黑背景配，在我们的底色上，深色下的蓝、浅色下的黄和白会看不清
        view.minimumContrastRatio = theme.dark ? 3 : 4.5
    }

    func start(_ command: [String]) {
        let process = LocalProcess(delegate: self, dispatchQueue: .main)
        self.process = process
        process.startProcess(executable: command[0], args: Array(command.dropFirst()), environment: Self.environment())
    }

    func terminate() {
        process?.terminate()
    }

    /// 与读取状态时用同一套环境，再加上终端类型和语言。
    static func environment(_ base: [String: String] = ProcessInfo.processInfo.environment,
                            locale: String = Locale.current.identifier) -> [String] {
        var environment = base
        environment["PATH"] = HistoryChatEnvironment.current()["PATH"]
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        if environment["LANG"] == nil {
            // 从访达打开的 App 没有这一项。地区与语言的组合不一定存在，例如 en_CN
            let name = locale + ".UTF-8"
            let valid = newlocale(LC_CTYPE_MASK, name, nil)
            environment["LANG"] = valid == nil ? "en_US.UTF-8" : name
            freelocale(valid)
        }
        return environment.map { "\($0.key)=\($0.value)" }
    }
}

/// 链接来自远端，默认的做法会在鼠标移上去时到本机查那个路径存不存在。
private final class RemoteTerminalView: TerminalView {
    override func pointerShowsHand(overLink link: String, isExplicit: Bool) -> Bool {
        SSHTerminalSession.webLink(link) != nil
    }

    override func resolveLocalLink(_ link: String, shellDirectory: URL?) -> TerminalLocalLinkResolution { .blocked }
}

extension SSHTerminalSession: TerminalViewDelegate {
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        process?.send(data: data) { _ in }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        var size = getWindowSize()
        _ = process?.updateWindowSize(&size)
    }

    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        guard let url = Self.webLink(request.link) else { return }
        NSWorkspace.shared.open(url)
    }

    /// 只打开网页。其他协议会启动本机的 App 或打开本机文件，不能由远端决定。
    static func webLink(_ link: String) -> URL? {
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host?.isEmpty == false else { return nil }
        return url
    }

    // 服务器上的程序用 OSC 52 读写这台 Mac 的剪贴板，只传文字
    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8), !text.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func clipboardRead(source: TerminalView) -> Data? {
        // 没有文字也要回答，否则 Vim 会一直等
        Data((pasteboard.string(forType: .string) ?? "").utf8)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

// LocalProcess 建立时指定了主队列，这些都在主线程回调
extension SSHTerminalSession: LocalProcessDelegate {
    nonisolated func dataReceived(slice: ArraySlice<UInt8>) {
        MainActor.assumeIsolated { view.feed(byteArray: slice) }
    }

    nonisolated func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated { onEnd(exitCode) }
    }

    nonisolated func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        MainActor.assumeIsolated { onEnd(nil) }
    }

    nonisolated func getWindowSize() -> winsize {
        MainActor.assumeIsolated {
            let size = view.terminalDimensions
            return winsize(ws_row: UInt16(clamping: size.rows), ws_col: UInt16(clamping: size.cols), ws_xpixel: 0, ws_ypixel: 0)
        }
    }
}
