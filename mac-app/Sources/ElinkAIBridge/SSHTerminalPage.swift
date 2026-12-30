import SwiftUI

/// 一台服务器的终端，占满“服务器”页。画面和连接都在 `SSHTerminalSessions` 里，离开这一页不会断。
struct SSHTerminalPage: View {
    let server: SSHServer
    @ObservedObject var terminals: SSHTerminalSessions
    let theme: PanelTheme
    let onBack: () -> Void

    var body: some View {
        let state = terminals.states[server.id]
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                PillButton(title: tr("返回", "Back"), icon: "chevron.left", theme: theme, action: onBack)
                    .fixedSize()
                    .help(tr("回到服务器列表，终端继续运行", "Back to servers. The terminal keeps running"))
                Text(server.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                Text((terminals.target(of: server.id) ?? server).address)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if let state {
                    StateBadge(text: Self.text(state), color: color(state)).fixedSize()
                }
                if case .ended = state {
                    PillButton(title: tr("重新连接", "Reconnect"), icon: "arrow.clockwise", theme: theme) {
                        terminals.open(server)
                    }
                    .fixedSize()
                } else {
                    PillButton(title: tr("断开", "Disconnect"), icon: "xmark", theme: theme) {
                        terminals.disconnect(server.id)
                    }
                    .fixedSize()
                }
            }
            SSHTerminalScreen(view: terminals.view(for: server.id), colors: theme.terminalColors) {
                terminals.apply(theme, to: server.id)
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: theme.terminalColors.background))
            .overlay {
                if state == .connecting {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(tr("正在登录…", "Logging in…"))
                            .font(.system(size: 11))
                            .foregroundStyle(theme.textSecondary)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(theme.glassBorder) }
        }
    }

    static func text(_ state: SSHTerminalSessions.State) -> String {
        switch state {
        case .connecting: return tr("登录中", "Logging in")
        case .running: return tr("运行中", "Running")
        // ssh 自己出错或连接断掉时是 255，其他退出码来自远端的 shell
        case .ended(255), .ended(nil): return tr("连接已断开", "Disconnected")
        case .ended: return tr("已退出", "Logged out")
        }
    }

    private func color(_ state: SSHTerminalSessions.State) -> Color {
        switch state {
        case .connecting: return theme.statusInfo
        case .running: return theme.statusHealthy
        case .ended(255), .ended(nil): return theme.statusWarning
        case .ended: return theme.textTertiary
        }
    }
}

/// 把终端画面放进页面。画面比页面活得久，所以每次都装进新的容器里，旧容器消失时不会带走它。
private struct SSHTerminalScreen: NSViewRepresentable {
    let view: NSView?
    /// 只用来在配色变化时触发更新
    let colors: (background: NSColor, text: NSColor)
    let applyTheme: () -> Void

    func makeNSView(context: Context) -> Container { Container() }

    func updateNSView(_ container: Container, context: Context) {
        if context.coordinator.colors.map({ $0 != colors }) ?? true || container.content !== view {
            context.coordinator.colors = colors
            applyTheme()
        }
        container.content = view
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator { var colors: (background: NSColor, text: NSColor)? }

    final class Container: NSView {
        weak var content: NSView? {
            didSet {
                guard content !== oldValue else { return }
                if oldValue?.superview === self { oldValue?.removeFromSuperview() }
                guard let content else { return }
                content.frame = bounds
                content.autoresizingMask = [.width, .height]
                addSubview(content)
                focus()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            focus()
        }

        /// 打开就能直接输入
        private func focus() {
            guard let window, let content else { return }
            window.makeFirstResponder(content)
        }
    }
}
