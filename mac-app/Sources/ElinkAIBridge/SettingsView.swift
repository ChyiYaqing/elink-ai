import AppKit
import SwiftUI

extension SettingsSection {
    var title: String {
        switch self {
        case .general: return tr("通用", "General")
        case .accounts: return tr("账号与同步", "Accounts & Sync")
        case .device: return tr("电子纸屏幕", "E-Paper Screen")
        case .network: return tr("网络与服务器", "Network & Servers")
        case .advanced: return tr("高级与更新", "Advanced & Updates")
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .accounts: return "person.crop.circle"
        case .device: return "display"
        case .network: return "network"
        case .advanced: return "slider.horizontal.3"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var windowModel: SettingsWindowModel
    @ObservedObject var model: PanelModel
    @ObservedObject var operations: AsyncOperationStore
    @ObservedObject var updater: UpdateChecker
    @ObservedObject var cluster: ClusterManager
    @ObservedObject private var cloud: CloudAccount
    @ObservedObject var mesh: MeshMonitor
    @Environment(\.colorScheme) private var scheme
    @AppStorage(AppTheme.Appearance.defaultsKey) private var appearance = AppTheme.Appearance.auto
    @State private var launchError: String?
    @State private var logError: String?
    @State private var lighthouseDraft: String
    @State private var claudeTokenInput = ""
    @State private var showRemoveClaudeTokenConfirmation = false
    @State private var expandedNodeID: String?
    @State private var vpsVeidInput = ""
    @State private var vpsLabelInput = ""
    @State private var vpsKeyInput = ""
    @State private var vpsPendingRemoval: String?
    @State private var vpsEditingVeid: String?
    @State private var vpsEditLabel = ""
    @State private var vpsEditKey = ""

    init(model: PanelModel, operations: AsyncOperationStore, windowModel: SettingsWindowModel, updater: UpdateChecker,
         cluster: ClusterManager, mesh: MeshMonitor, initialExpandedNodeID: String? = nil) {
        self.windowModel = windowModel
        self.model = model
        self.operations = operations
        self.updater = updater
        self.cluster = cluster
        self.cloud = cluster.cloud
        self.mesh = mesh
        _expandedNodeID = State(initialValue: initialExpandedNodeID)
        _lighthouseDraft = State(initialValue: model.lighthouseURL)
    }

    var body: some View {
        let theme = PanelTheme(appearance.scheme ?? scheme, model.theme)
        HStack(spacing: 0) {
            sidebar(theme)
            Divider()
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(windowModel.section.title)
                                .font(.system(size: 20, weight: .bold, design: .rounded))
                                .foregroundStyle(theme.textPrimary)
                            cards(theme)
                        }
                        .frame(idealWidth: 500, maxWidth: 540, alignment: .leading)
                        .padding(16)
                        .frame(maxWidth: .infinity)
                    }
                    .id(windowModel.section)
                    .onAppear { scrollToPendingAnchor(using: proxy) }
                    .onChange(of: windowModel.scrollRequestID) { _ in scrollToPendingAnchor(using: proxy) }
                }
            }
        }
        .background(theme.backgroundGradient)
        .environment(\.colorScheme, appearance.scheme ?? scheme)
        .onChange(of: model.lighthouseURL) { lighthouseDraft = $0 }
    }

    private func scrollToPendingAnchor(using proxy: ScrollViewProxy) {
        guard let anchor = windowModel.scrollAnchor else { return }
        windowModel.scrollAnchor = nil
        DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .top) }
    }

    private func sidebar(_ theme: PanelTheme) -> some View {
        VStack(spacing: 4) {
            ForEach(SettingsSection.allCases) { section in
                let selected = section == windowModel.section
                Button {
                    windowModel.section = section
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: section.icon).frame(width: 17)
                        Text(section.title).lineLimit(1)
                    }
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? theme.accentForeground : theme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .background(RoundedRectangle(cornerRadius: 8).fill(theme.accentGradient).opacity(selected ? 1 : 0))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer()
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 8)
        .frame(width: 184)
        .background(theme.glassBackground)
    }

    @ViewBuilder
    private func cards(_ theme: PanelTheme) -> some View {
        switch windowModel.section {
        case .general:
            languageSettings(theme)
            themeSettings(theme)
            launchSettings(theme)
            if let launchError { Text(launchError).foregroundStyle(theme.statusWarning) }
            behaviorSettings(theme)
            globalHotKeySettings(theme)
        case .accounts:
            clusterSettings(theme)
            accountSettings(theme)
            claudeCredentialSettings(theme)
        case .device:
            deviceSettings(theme)
        case .network:
            lighthouseSettings(theme)
            vpsSettings(theme)
        case .advanced:
            updateSettings(theme)
                .id(SettingsWindowModel.ScrollAnchor.updates)
            agentSessionsSettings(theme)
            systemSettings(theme)
            logSettings(theme)
            aboutSettings(theme)
        }
    }

    private func globalHotKeySettings(_ theme: PanelTheme) -> some View {
        let binding = windowModel.globalHotKeyBinding
        let choices = HotKeyBinding.presets.contains(binding) ? HotKeyBinding.presets : HotKeyBinding.presets + [binding]
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                settingsHeader(theme, icon: "keyboard", color: theme.controlAccent,
                               title: tr("全局快捷键", "Global Shortcuts"),
                               subtitle: tr("使用 Carbon 打开或聚焦主窗口，无需辅助功能权限。",
                                            "Open or focus the main window via Carbon. No Accessibility permission required."))
                Toggle(tr("启用全局快捷键", "Enable Global Shortcut"), isOn: Binding(
                    get: { windowModel.globalHotKeyEnabled }, set: windowModel.selectGlobalHotKeyEnabled
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(theme.statusHealthy)
                .scaleEffect(0.78)
            }
            HStack {
                Text(tr("打开主窗口", "Open Main Window"))
                Spacer()
                Picker(tr("快捷键", "Shortcut"), selection: Binding(
                    get: { windowModel.globalHotKeyBinding }, set: windowModel.selectGlobalHotKeyBinding
                )) {
                    ForEach(choices, id: \.self) { Text($0.displayString).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Button(tr("恢复默认", "Reset Default")) {
                    windowModel.selectGlobalHotKeyBinding(.defaultMainWindow)
                }
                .disabled(binding == .defaultMainWindow)
            }
            if let conflict = windowModel.globalHotKeyConflict {
                StateBadge(text: conflict, color: theme.statusWarning)
            }
            if let error = windowModel.globalHotKeyError {
                Text(error).font(.caption).foregroundStyle(theme.statusCritical)
            }
        }
        .foregroundStyle(theme.textPrimary)
        .padding(12)
        .glassCard(theme)
    }

    private func behaviorSettings(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(tr("关闭最后一个窗口", "Close last window"))
                Spacer()
                Picker(tr("关闭最后一个窗口", "Close last window"), selection: Binding(
                    get: { windowModel.windowCloseBehavior },
                    set: windowModel.selectWindowCloseBehavior
                )) {
                    Text(tr("保留在菜单栏后台运行", "Keep running in menu bar")).tag(WindowCloseBehavior.keepRunningInMenuBar)
                    Text(tr("退出应用", "Quit app")).tag(WindowCloseBehavior.quitApp)
                }
                .labelsHidden()
            }
            HStack {
                Text(tr("Dock 图标", "Dock icon"))
                Spacer()
                Picker(tr("Dock 图标", "Dock icon"), selection: Binding(
                    get: { windowModel.dockVisibilityPolicy },
                    set: windowModel.selectDockVisibilityPolicy
                )) {
                    Text(tr("仅在窗口打开时显示", "Show while windows are open")).tag(DockVisibilityPolicy.whileWindowsOpen)
                    Text(tr("始终在 Dock 显示", "Always show in Dock")).tag(DockVisibilityPolicy.always)
                }
                .labelsHidden()
            }
        }
        .foregroundStyle(theme.textPrimary)
        .padding(12)
        .glassCard(theme)
    }

    private func launchSettings(_ theme: PanelTheme) -> some View {
        HStack(spacing: 8) {
            settingsHeader(theme, icon: "power", color: theme.statusHealthy,
                           title: tr("开机自启动", "Launch at Login"),
                           subtitle: tr("登录 macOS 时自动启动 Elink AI", "Launch Elink AI automatically when you log in to macOS"))
            Toggle("", isOn: Binding(
                get: { model.launchAtLogin },
                set: { enabled in
                    do {
                        try LaunchAtLogin.setEnabled(enabled)
                        launchError = nil
                        model.launchAtLogin = enabled
                        Log.user("launch at login \(enabled ? "enabled" : "disabled")")
                    } catch {
                        Log.warning("set launch at login failed: \(error.localizedDescription)", category: "user")
                        launchError = tr("设置开机自启动失败：\(error.localizedDescription)",
                                         "Failed to set launch at login: \(error.localizedDescription)")
                    }
                }
            ))
            .toggleStyle(.switch)
            .tint(theme.statusHealthy)
            .scaleEffect(0.78)
            .labelsHidden()
            .accessibilityLabel(tr("开机自启动", "Launch at Login"))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    private func languageSettings(_ theme: PanelTheme) -> some View {
        HStack(spacing: 8) {
            settingsHeader(theme, icon: "globe",
                           color: PanelTheme.codexColor(dark: theme.dark),
                           title: tr("语言", "Language"),
                           subtitle: tr("界面显示语言", "Interface display language"))
            Picker(tr("语言", "Language"), selection: Binding(
                get: { model.language },
                set: { value in
                    AppLanguage.current = value
                    model.language = value
                }
            )) {
                Text(tr("自动", "Auto")).tag(AppLanguage.auto)
                Text("中文").tag(AppLanguage.chinese)
                Text("English").tag(AppLanguage.english)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .tint(theme.controlAccent)
            .frame(width: 206, alignment: .trailing)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    private func themeSettings(_ theme: PanelTheme) -> some View {
        VStack(spacing: 10) {
            HStack {
                settingsHeader(theme, icon: "circle.lefthalf.filled", color: theme.statusInfo,
                               title: tr("外观", "Appearance"), subtitle: tr("自动跟随系统", "Auto follows macOS"))
                Picker(tr("外观", "Appearance"), selection: $appearance) {
                    Text(tr("自动", "Auto")).tag(AppTheme.Appearance.auto)
                    Text(tr("浅色", "Light")).tag(AppTheme.Appearance.light)
                    Text(tr("深色", "Dark")).tag(AppTheme.Appearance.dark)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .tint(theme.controlAccent)
                .frame(width: 206, alignment: .trailing)
            }
            HStack {
                settingsHeader(theme, icon: "paintpalette.fill",
                               color: PanelTheme.claudeColor(dark: theme.dark),
                               title: tr("主题", "Theme"),
                               subtitle: tr("面板配色", "Panel color scheme"))
                Picker(tr("主题", "Theme"), selection: Binding(
                    get: { model.theme },
                    set: { value in
                        Log.user("switch theme to \(value.rawValue)")
                        AppTheme.current = value
                        model.theme = value
                    }
                )) {
                    ForEach(AppTheme.allCases, id: \.self) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .tint(theme.controlAccent)
                .frame(width: 206, alignment: .trailing)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    private var cloudSubtitle: String {
        if cloud.needsLogin { return tr("登录已失效，请重新登录", "Session expired. Sign in again.") }
        if cloud.signedIn {
            if cloud.syncing { return tr("正在同步…", "Syncing…") }
            if cloud.errorMessage != nil { return tr("同步遇到问题", "Sync needs attention") }
            if let last = cloud.lastSync {
                let time = CloudAccountView.timestamp(last)
                return tr("上次同步 \(time)", "Last sync \(time)")
            }
            return tr("等待首次同步", "Waiting for first sync")
        }
        return tr("登录 Elink，在设备间同步用量", "Sign in to sync usage across devices")
    }

    private func clusterSettings(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            settingsHeader(theme, icon: "icloud.fill",
                           color: cloud.needsLogin ? theme.statusWarning : theme.statusInfo,
                           title: tr("Elink 云同步与设备管理", "Elink Cloud Sync & Devices"),
                           subtitle: cloudSubtitle)
            if cloud.signedIn {
                CloudAccountView(cloud: cloud, nodes: cluster.nodes, theme: theme)
                    .task { await cloud.refreshDevices() }
            } else {
                Button {
                    model.onOpenCloudAccount?()
                } label: {
                    Text(cloud.needsLogin ? tr("重新登录", "Sign In Again") : tr("登录或注册", "Sign In or Register"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(theme.controlAccent)
            }
            if cluster.enabled && cloud.email == nil {
                Divider()
                Text(tr("登录后停止直连，当前集群的用量历史会同步到该账号。",
                        "Signing in ends direct sync and adds this cluster’s usage history to your account."))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(theme.textSecondary)
                ForEach(cluster.nodes) { node in
                    clusterNodeRow(node, theme: theme)
                }
            }
            AsyncStatusBanner(operations: operations, scope: .cloudSync, theme: theme)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    private func clusterNodeRow(_ node: ClusterNodeRecord, theme: PanelTheme) -> some View {
        let local = node.nodeID == cluster.nodeID
        let online = node.isOnline()
        let expanded = expandedNodeID == node.nodeID
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                Log.user(expanded ? "collapse cluster node detail" : "expand cluster node detail")
                withAnimation(.easeOut(duration: 0.16)) {
                    expandedNodeID = expanded ? nil : node.nodeID
                }
            } label: {
                clusterNodeSummary(node, local: local, online: online,
                                   expanded: expanded, theme: theme)
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? tr("已展开", "Expanded") : tr("已折叠", "Collapsed"))

            if expanded {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Self.clusterNodeDetails(node, isLocal: local,
                                                    localEndpoint: cluster.localEndpoint,
                                                    peers: cluster.discoveredPeers,
                                                    stun: local ? model.natObservation : nil,
                                                    stunUnavailable: local && model.natUnavailable),
                            id: \.label) { row in
                        HStack(alignment: .top, spacing: 6) {
                            Text(row.label)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(theme.textTertiary)
                                .frame(width: 54, alignment: .leading)
                            Text(row.value)
                                .font(.system(size: 8, weight: .semibold, design: .rounded))
                                .foregroundStyle(theme.textSecondary)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(.leading, 34)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(theme.glassBackground.opacity(theme.dark ? 0.72 : 0.58))
        )
    }

    private func clusterNodeSummary(_ node: ClusterNodeRecord, local: Bool, online: Bool,
                                    expanded: Bool, theme: PanelTheme) -> some View {
        HStack(spacing: 8) {
            Image(systemName: local ? "laptopcomputer" : "desktopcomputer")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(online ? theme.statusInfo : theme.textTertiary)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill((online ? theme.statusInfo : theme.textTertiary).opacity(theme.dark ? 0.16 : 0.08))
                )
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(node.name)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    if local {
                        Text(tr("本机", "This Host"))
                            .font(.system(size: 7, weight: .bold, design: .rounded))
                            .foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(theme.glassBackground))
                    }
                }
                Text(local
                     ? tr("本机节点", "This node")
                     : node.lastSyncAt.map { tr("同步于 \($0.formatted(date: .omitted, time: .shortened))",
                                               "Synced at \($0.formatted(date: .omitted, time: .shortened))") }
                        ?? (online ? tr("已连接，等待首次同步", "Connected, awaiting first sync")
                                   : tr("尚未同步", "Not synced yet")))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
            }
            Spacer(minLength: 6)
            StateBadge(
                text: online ? tr("在线", "Online") : tr("离线", "Offline"),
                color: online ? theme.statusHealthy : theme.textTertiary
            )
            Image(systemName: "chevron.down")
                .font(.system(size: 7, weight: .bold))
                .foregroundStyle(theme.textTertiary)
                .rotationEffect(.degrees(expanded ? 0 : -90))
        }
        .contentShape(Rectangle())
    }

    struct ClusterNodeDetailRow: Equatable {
        let label: String
        let value: String
    }

    /// 节点详情：连接地址优先用已记录的 endpoint，其次用 Bonjour 发现结果，本机则用局域网地址
    static func clusterNodeDetails(_ node: ClusterNodeRecord, isLocal: Bool,
                                   localEndpoint: String?,
                                   peers: [DiscoveredClusterPeer],
                                   stun: StunObservation? = nil,
                                   stunUnavailable: Bool = false) -> [ClusterNodeDetailRow] {
        let address = isLocal
            ? localEndpoint
            : (node.endpoint ?? peers.first { $0.nodeID == node.nodeID }?.endpoint)
        var rows = [
            ClusterNodeDetailRow(label: tr("连接地址", "Address"),
                                 value: address ?? tr("未知", "Unknown")),
            ClusterNodeDetailRow(label: tr("节点 ID", "Node ID"), value: node.nodeID)
        ]
        // 出口 NAT 是本机自己的属性，只挂在本机这一行上
        if isLocal, let nat = UsagePanelView.clusterNatDetail(stun, unavailable: stunUnavailable) {
            rows.append(ClusterNodeDetailRow(label: tr("出口 NAT", "Egress NAT"), value: nat))
        }
        guard !isLocal else { return rows }
        rows.append(ClusterNodeDetailRow(
            label: tr("最后在线", "Last seen"),
            value: node.lastSeenAt.map(Self.clusterTimestamp) ?? tr("未知", "Unknown")
        ))
        rows.append(ClusterNodeDetailRow(
            label: tr("最后同步", "Last sync"),
            value: node.lastSyncAt.map(Self.clusterTimestamp) ?? tr("尚未同步", "Not synced yet")
        ))
        return rows
    }

    private static func clusterTimestamp(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    private func accountSettings(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            settingsHeader(
                theme, icon: "person.2.fill", color: theme.statusInfo,
                title: tr("用量账号", "Usage accounts"),
                subtitle: tr("在此文件中配置本机的多个服务账号，重启应用后生效。",
                             "Configure multiple local accounts in this file, then restart Elink AI.")
            )
            Text(QuotaConfiguration.url.path)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(theme.textSecondary)
                .textSelection(.enabled)
            PillButton(title: tr("在访达中显示", "Show in Finder"), icon: "folder", theme: theme) {
                let url = QuotaConfiguration.url
                if FileManager.default.fileExists(atPath: url.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else {
                    NSWorkspace.shared.open(url.deletingLastPathComponent())
                }
            }
        }
        .padding(12)
        .glassCard(theme)
    }

    private func claudeCredentialSettings(_ theme: PanelTheme) -> some View {
        let configured = model.claudeCredentialState == .configured
        let invalid = model.claudeCredentialState == .invalid
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                settingsHeader(
                    theme,
                    icon: "key.fill",
                    color: PanelTheme.claudeColor(dark: theme.dark),
                    title: tr("Claude 认证", "Claude Authentication"),
                    subtitle: claudeCredentialSubtitle
                )
                StateBadge(
                    text: claudeCredentialBadge,
                    color: model.claudeCredentialValidating ? theme.statusInfo
                        : configured ? theme.statusHealthy
                        : invalid || model.claudeCredentialState == .unavailable
                            ? theme.statusWarning : theme.textTertiary
                )
            }

            Text(tr("先运行 `claude setup-token`，再把生成的长期 token 粘贴到这里。Elink 不会将它写入配置或日志。",
                    "Run `claude setup-token`, then paste the generated long-lived token here. Elink never writes it to settings or logs."))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                SecureField(
                    configured
                        ? tr("粘贴新 token 以替换", "Paste a new token to replace")
                        : invalid
                            ? tr("粘贴新 token 以修复", "Paste a new token to repair")
                            : tr("粘贴长期 token", "Paste long-lived token"),
                    text: $claudeTokenInput
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 10, design: .monospaced))
                .onSubmit { saveClaudeToken() }
                .disabled(model.claudeCredentialValidating)
                PillButton(
                    title: model.claudeCredentialValidating
                        ? tr("验证中", "Validating")
                        : configured ? tr("替换", "Replace")
                            : invalid ? tr("修复", "Repair") : tr("保存", "Save"),
                    icon: model.claudeCredentialValidating ? "hourglass" : "checkmark.shield.fill",
                    theme: theme
                ) { saveClaudeToken() }
                .disabled(model.claudeCredentialValidating
                          || claudeTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            HStack(spacing: 8) {
                WideButton(title: tr("复制生成命令", "Copy Setup Command"),
                           icon: "doc.on.doc", theme: theme) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("claude setup-token", forType: .string)
                    if operations.phase(for: .claudeTokenValidation) == .idle {
                        operations.succeed(.claudeTokenValidation, message: tr("已复制：claude setup-token",
                                                                               "Copied: claude setup-token"))
                    }
                }
                if model.canRemoveClaudeCredential {
                    DestructiveButton(title: invalid
                                      ? tr("重置 Elink token", "Reset Elink Token")
                                      : tr("移除 Elink token", "Remove Elink Token"),
                                      icon: "trash", theme: theme,
                                      hint: tr("删除 Elink 自己的 Keychain 条目并恢复自动凭据发现",
                                               "Deletes Elink's Keychain item and restores automatic credential discovery")) {
                        showRemoveClaudeTokenConfirmation = true
                    }
                    .disabled(model.claudeCredentialValidating)
                }
            }
            AsyncStatusBanner(operations: operations, scope: .claudeTokenValidation, theme: theme)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
        .alert(tr("移除 Elink 的 Claude token？", "Remove Elink's Claude token?"),
               isPresented: $showRemoveClaudeTokenConfirmation) {
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("移除", "Remove"), role: .destructive) {
                if model.onRemoveClaudeToken?() == true { claudeTokenInput = "" }
            }
        } message: {
            Text(tr("只会删除 Elink 自己的 Keychain 条目；Claude Code 的登录不会改变。Elink 将恢复自动发现凭据。",
                    "Only Elink's Keychain item is deleted. Claude Code stays signed in and Elink returns to automatic credential discovery."))
        }
    }

    private var claudeCredentialSubtitle: String {
        switch model.claudeCredentialState {
        case .automatic:
            return tr("独立于终端进程，避免短期凭据过期",
                      "Independent of terminal processes and short-lived credentials")
        case .configured:
            return tr("长期 token 已安全存入本机 Keychain",
                      "Long-lived token stored securely in this Mac's Keychain")
        case .invalid:
            return tr("Keychain 条目已损坏，请修复或重置",
                      "The Keychain item is invalid; repair or reset it")
        case .unavailable:
            return tr("无法访问 Elink Keychain",
                      "Elink's Keychain item is unavailable")
        }
    }

    private var claudeCredentialBadge: String {
        if model.claudeCredentialValidating { return tr("验证中", "Validating") }
        switch model.claudeCredentialState {
        case .automatic: return tr("自动", "Automatic")
        case .configured: return tr("已配置", "Configured")
        case .invalid: return tr("需重置", "Reset needed")
        case .unavailable: return tr("不可用", "Unavailable")
        }
    }

    private func saveClaudeToken() {
        guard !model.claudeCredentialValidating else { return }
        let token = claudeTokenInput
        model.onSaveClaudeToken?(token) { [input = $claudeTokenInput] saved in
            if saved, input.wrappedValue == token { input.wrappedValue = "" }
        }
    }

    static func bridgeBaseURL(from address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if var components = URLComponents(string: trimmed), components.scheme != nil, components.host != nil {
            components.path = ""
            components.query = nil
            components.fragment = nil
            return components.string ?? trimmed
        }
        var base = trimmed
        while base.hasSuffix("/") { base.removeLast() }
        let suffix = "/v1/status"
        if base.hasSuffix(suffix) { base.removeLast(suffix.count) }
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }

    private func deviceSettings(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                settingsHeader(
                    theme,
                    icon: "display",
                    color: theme.statusInfo,
                    title: tr("屏幕连接", "Screen Connection"),
                    subtitle: model.deviceConnectionEnabled
                        ? tr("树莓派电子纸的地址与配对", "Raspberry Pi e-paper address and pairing")
                        : tr("已关闭 · 本机仅采集与同步用量", "Off · this host only collects and syncs usage")
                )
                Toggle("", isOn: Binding(
                    get: { model.deviceConnectionEnabled },
                    set: { model.onSetDeviceConnectionEnabled?($0) }
                ))
                .toggleStyle(.switch)
                .tint(theme.statusHealthy)
                .scaleEffect(0.78)
                .labelsHidden()
                .accessibilityLabel(tr("屏幕连接", "Screen Connection"))
                .accessibilityHint(model.deviceConnectionEnabled
                    ? tr("关闭电子纸设备发现、轮询与刷新", "Turn off e-paper device discovery, polling and refresh")
                    : tr("开启电子纸设备连接", "Turn on e-paper device connection"))
            }

            if model.deviceConnectionEnabled {
                HStack(spacing: 8) {
                    TextField(tr("例如 192.168.1.50:8766", "e.g. 192.168.1.50:8766"), text: $model.deviceHost)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                    PillButton(title: tr("保存", "Save"), icon: "checkmark", theme: theme) {
                        model.onSaveHost?(model.deviceHost)
                    }
                }
                HStack(spacing: 8) {
                    PillButton(title: tr("自动配对屏幕", "Auto-Pair Screen"), icon: "antenna.radiowaves.left.and.right", theme: theme) {
                        model.onAutoPair?()
                    }
                    PillButton(title: tr("设为数据桥接", "Set as Data Bridge"), icon: "point.3.connected.trianglepath.dotted", theme: theme) {
                        model.onPointHere?()
                    }
                    PillButton(title: tr("设备状态页", "Device Status Page"), icon: "safari", theme: theme) {
                        model.onOpenDeviceStatus?()
                    }
                }
                .disabled(operations.isDeviceBusy)
                AsyncStatusBanner(operations: operations, scope: .deviceAutoPair, theme: theme)
                AsyncStatusBanner(operations: operations, scope: .deviceAction, theme: theme)
            }
            Divider()
            HStack {
                let baseURL = Self.bridgeBaseURL(from: model.bridgeAddress)
                Text(baseURL)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                    .textSelection(.enabled)
                Spacer()
                PillButton(title: tr("复制桥接地址", "Copy Bridge Address"), icon: "doc.on.doc", theme: theme) {
                    model.onCopyBridgeAddress?()
                }
            }
            AsyncStatusBanner(operations: operations, scope: .bridgeAddress, theme: theme)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    private func lighthouseSettings(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            settingsHeader(theme, icon: "network", color: theme.statusInfo,
                           title: tr("Nebula Lighthouse 与出口 NAT", "Nebula Lighthouse & Egress NAT"),
                           subtitle: tr("设备清单由运行 elink-tui --headless 的 Lighthouse 提供，留空可关闭。",
                                        "A Lighthouse running elink-tui --headless provides the roster. Leave blank to disable it."))
            if let nat = UsagePanelView.clusterNatDetail(model.natObservation, unavailable: model.natUnavailable) {
                Text(tr("出口 NAT：\(nat)", "Egress NAT: \(nat)"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                    .textSelection(.enabled)
            }
            HStack {
                TextField(tr("Lighthouse 地址，例如 192.168.100.200:8767",
                             "Lighthouse address, e.g. 192.168.100.200:8767"), text: $lighthouseDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(saveLighthouse)
                PillButton(title: tr("保存", "Save"), icon: "checkmark", theme: theme, action: saveLighthouse)
            }
        }
        .padding(12)
        .glassCard(theme)
    }

    func saveLighthouse() {
        model.onSaveLighthouse?(lighthouseDraft.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - KiwiVM

    private func vpsSettings(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            settingsHeader(theme, icon: "server.rack", color: theme.statusInfo,
                           title: tr("KiwiVM 服务器", "KiwiVM Servers"),
                           subtitle: Self.vpsSettingsSubtitle(count: model.vpsServers.count))
            Text(tr("在 KiwiVM 面板的 API 页面开启 API 并复制 VM ID 与 API key。Elink 只读取状态，不会执行开关机。",
                    "Enable the API on KiwiVM's API page, then copy the VM ID and API key. Elink only reads status; it never starts or stops a VPS."))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(model.vpsServers, id: \.veid) { server in
                if vpsEditingVeid == server.veid {
                    vpsEditor(server, theme)
                } else {
                    HStack(spacing: 8) {
                        Text(server.label)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                            .lineLimit(1)
                        Text(server.veid)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(theme.textTertiary)
                        Spacer(minLength: 0)
                        RowIconButton(
                            icon: "pencil", theme: theme,
                            label: tr("编辑 \(server.label)", "Edit \(server.label)"),
                            hint: tr("修改名称或更换 API key", "Rename it or replace its API key"),
                            hoverColor: theme.statusInfo
                        ) {
                            vpsEditLabel = server.label
                            vpsEditKey = ""
                            Self.changeVPSEdit(to: server.veid, editing: $vpsEditingVeid, operations: operations)
                        }
                        .disabled(model.vpsSaving)
                        RowIconButton(
                            icon: "trash", theme: theme,
                            label: tr("移除 \(server.label)", "Remove \(server.label)"),
                            hint: tr("删除这台的 API key 并停止读取它",
                                     "Deletes this server's API key and stops reading it")
                        ) { vpsPendingRemoval = server.veid }
                        .disabled(model.vpsSaving)
                    }
                }
            }

            if model.vpsServers.count < KiwiVMCredentialStore.maxServers {
                HStack(spacing: 6) {
                    TextField(tr("VM ID", "VM ID"), text: $vpsVeidInput)
                        .frame(width: 76)
                    TextField(tr("名称", "Name"), text: $vpsLabelInput)
                        .frame(width: 96)
                    SecureField(tr("API key", "API key"), text: $vpsKeyInput)
                        .onSubmit { saveVPS() }
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 10, design: .monospaced))
                .disabled(model.vpsSaving)

                PillButton(title: model.vpsSaving
                            ? tr("验证中", "Validating")
                            : tr("添加服务器", "Add Server"),
                           icon: model.vpsSaving ? "hourglass" : "checkmark.shield.fill",
                           theme: theme) { saveVPS() }
                    .disabled(model.vpsSaving
                              || vpsVeidInput.trimmingCharacters(in: .whitespaces).isEmpty
                              || vpsKeyInput.trimmingCharacters(in: .whitespaces).isEmpty)
            } else {
                Text(tr("已达到 \(KiwiVMCredentialStore.maxServers) 台上限，移除一台后才能再添加",
                        "At the \(KiwiVMCredentialStore.maxServers)-server limit; remove one to add another"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
            }
            AsyncStatusBanner(operations: operations, scope: .vpsValidation, theme: theme)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
        .alert(tr("移除这台服务器？", "Remove this server?"),
               isPresented: Binding(get: { vpsPendingRemoval != nil },
                                    set: { if !$0 { vpsPendingRemoval = nil } })) {
            Button(tr("取消", "Cancel"), role: .cancel) { vpsPendingRemoval = nil }
            Button(tr("移除", "Remove"), role: .destructive) {
                if let veid = vpsPendingRemoval { model.onRemoveVPS?(veid) }
                vpsPendingRemoval = nil
            }
        } message: {
            Text(tr("只会删除本机保存的 API key，服务器本身不受影响。",
                    "Only the API key stored on this Mac is deleted. The server itself is untouched."))
        }
    }

    static func vpsSettingsSubtitle(count: Int) -> String {
        count == 0
            ? tr("未添加服务器 · 添加后在主页显示", "No servers yet · they appear on the main page once added")
            : tr("\(count) 台 · 面板打开时每 5 分钟读取一次",
                 "\(count) server(s) · read every 5 minutes while the panel is open")
    }

    /// VM ID 不给改：它是这台的身份，换 VM ID 就是换一台，走删除再添加。
    private func vpsEditor(_ server: (veid: String, label: String), _ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(server.veid)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(theme.textTertiary)
                    .frame(width: 76, alignment: .leading)
                TextField(tr("名称", "Name"), text: $vpsEditLabel)
                    .frame(width: 96)
                SecureField(tr("新 API key（留空不换）", "New API key (blank keeps it)"),
                            text: $vpsEditKey)
                    .onSubmit { saveVPSEdit(server.veid) }
            }
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 10, design: .monospaced))
            .disabled(model.vpsSaving)

            HStack(spacing: 6) {
                PillButton(title: model.vpsSaving ? tr("验证中", "Validating") : tr("保存", "Save"),
                           icon: model.vpsSaving ? "hourglass" : "checkmark",
                           theme: theme) { saveVPSEdit(server.veid) }
                    .disabled(model.vpsSaving)
                PillButton(title: tr("取消", "Cancel"), icon: "xmark", theme: theme) {
                    Self.changeVPSEdit(to: nil, editing: $vpsEditingVeid, operations: operations)
                }
                .disabled(model.vpsSaving)
            }
        }
    }

    static func changeVPSEdit(to veid: String?, editing: Binding<String?>, operations: AsyncOperationStore) {
        guard editing.wrappedValue != veid, !operations.isRunning(.vpsValidation) else { return }
        if case .failed = operations.phase(for: .vpsValidation) {
            operations.dismiss(.vpsValidation)
        }
        editing.wrappedValue = veid
    }

    /// 只改名不碰网络；换了 key 就和添加一样，先向 KiwiVM 验证再落盘。
    private func saveVPSEdit(_ veid: String) {
        guard !model.vpsSaving else { return }
        if vpsEditKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            model.onRenameVPS?(veid, vpsEditLabel)
            vpsEditingVeid = nil
            return
        }
        Self.saveVPSKey(model: model, veid: veid, editing: $vpsEditingVeid, label: $vpsEditLabel, input: $vpsEditKey)
    }

    static func saveVPSKey(model: PanelModel, veid: String, editing: Binding<String?>,
                           label: Binding<String>, input: Binding<String>) {
        let name = label.wrappedValue
        let key = input.wrappedValue
        model.onSaveVPS?(veid, name, key) { saved in
            guard saved, editing.wrappedValue == veid, label.wrappedValue == name, input.wrappedValue == key else { return }
            input.wrappedValue = ""
            editing.wrappedValue = nil
        }
    }

    private func saveVPS() {
        guard !model.vpsSaving else { return }
        let draft = (vpsVeidInput, vpsLabelInput, vpsKeyInput)
        model.onSaveVPS?(draft.0, draft.1, draft.2) { [id = $vpsVeidInput, label = $vpsLabelInput, key = $vpsKeyInput] saved in
            guard saved, (id.wrappedValue, label.wrappedValue, key.wrappedValue) == draft else { return }
            id.wrappedValue = ""
            label.wrappedValue = ""
            key.wrappedValue = ""
        }
    }

    private func agentSessionsSettings(_ theme: PanelTheme) -> some View {
        HStack(spacing: 8) {
            settingsHeader(theme, icon: "terminal.fill",
                           color: theme.textSecondary,
                           title: tr("Agent 会话", "Agent Sessions"),
                           subtitle: tr("在面板显示运行中的 Claude Code / Codex 会话",
                                        "Show running Claude Code / Codex sessions in the panel"))
            Toggle("", isOn: Binding(
                get: { model.agentSessionsEnabled },
                set: { model.onSetAgentSessionsEnabled?($0) }
            ))
            .toggleStyle(.switch)
            .tint(theme.statusHealthy)
            .scaleEffect(0.78)
            .labelsHidden()
            .accessibilityLabel(tr("Agent 会话", "Agent Sessions"))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    var systemStatusRows: [(label: String, value: String)] {
        [
            (tr("登录启动项", "LaunchAgent"), model.launchAtLogin ? tr("已启用", "Enabled") : tr("已关闭", "Off")),
            (tr("ICMP 套接字", "ICMP socket"), mesh.icmpAvailable ? tr("可用", "Available") : tr("不可用", "Unavailable")),
            (tr("本地 HTTP 桥接", "Local HTTP bridge"), model.bridgeAddress)
        ]
    }

    private func systemSettings(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(tr("系统与权限", "System & Permissions"), systemImage: "checkmark.shield")
                .font(.headline)
                .foregroundStyle(theme.textPrimary)
            ForEach(systemStatusRows, id: \.label) { row in
                HStack {
                    Text(row.label)
                    Spacer()
                    Text(row.value).textSelection(.enabled)
                }
                .font(.callout)
                .foregroundStyle(theme.textSecondary)
            }
        }
        .padding(12)
        .glassCard(theme)
    }

    private func logSettings(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            settingsHeader(theme, icon: "doc.text.fill", color: theme.textTertiary,
                           title: tr("日志", "Logs"), subtitle: tr("查看桥接应用运行日志", "View the bridge app's runtime logs"))
            if let logError { Text(logError).foregroundStyle(theme.statusWarning) }
            Text(AppInfo.logPath)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(theme.textSecondary)
                .textSelection(.enabled)
            WideButton(title: tr("在控制台中打开", "Open in Console"), icon: "doc.text", theme: theme) {
                logError = nil
                let url = Log.fileURL()
                Log.flush()
                if let console = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Console") {
                    NSWorkspace.shared.open([url], withApplicationAt: console, configuration: .init()) { _, error in
                        if let error {
                            DispatchQueue.main.async { logError = error.localizedDescription }
                        }
                    }
                } else {
                    logError = tr("无法使用 Console 打开日志文件：\(url.path)",
                                  "Could not open the log file with Console: \(url.path)")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    private func aboutSettings(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            settingsHeader(theme, icon: "info.circle.fill", color: theme.statusCritical,
                           title: tr("关于", "About"), subtitle: tr("版本 \(AppInfo.version)", "Version \(AppInfo.version)"))
            WideButton(title: tr("在 GitHub 查看", "View on GitHub"), icon: "link", theme: theme) {
                Log.user("open project page on GitHub")
                NSWorkspace.shared.open(AppInfo.repoURL)
            }
            Text(tr("在 GitHub 反馈问题或参与贡献", "Report issues or contribute on GitHub"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.textTertiary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    private func updateSettings(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            settingsHeader(theme, icon: "arrow.down.circle.fill", color: theme.statusHealthy,
                           title: tr("软件更新", "Software Update"),
                           subtitle: tr("当前版本 \(updater.currentVersion)", "Current version \(updater.currentVersion)"))
            UpdateCheckButton(checking: updater.isChecking, theme: theme) {
                Log.user("check for application updates")
                updater.check()
            }
            .disabled(updater.isChecking || updater.isInstalling)

            AsyncStatusBanner(operations: operations, scope: .appUpdate, theme: theme)
            if operations.phase(for: .appUpdate) == .idle {
                updateStatus(theme).font(.system(size: 9, weight: .semibold))
            }

            if case .relaunchFailed = updater.installState {
                WideButton(title: updateInstallTitle, icon: "arrow.clockwise", theme: theme) {
                    updater.relaunchInstalledUpdate()
                }
            } else if updater.state == .updateAvailable {
                if updater.canInstallAvailableUpdate {
                    WideButton(title: updateInstallTitle, icon: "arrow.triangle.2.circlepath", theme: theme) {
                        updater.installAvailableUpdate()
                    }
                    .disabled(updater.isChecking || updater.isInstalling)
                }
                // 不能自动安装、或自动安装失败时，保留手动下载入口。
                if !updater.canInstallAvailableUpdate || updateInstallFailed {
                    WideButton(title: tr("下载 v\(updater.latestVersion ?? "最新版") DMG",
                                         "Download v\(updater.latestVersion ?? "latest") DMG"),
                               icon: "arrow.down.to.line.compact", theme: theme) {
                        updater.openAvailableUpdate()
                    }
                }
            }

            if let lastCheckedAt = updater.lastCheckedAt {
                HStack(spacing: 4) {
                    Image(systemName: "clock.fill").font(.system(size: 8))
                    Text(tr("上次检查：\(lastCheckedAt.formatted(date: .abbreviated, time: .shortened))",
                            "Last checked: \(lastCheckedAt.formatted(date: .abbreviated, time: .shortened))"))
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(theme.textTertiary)
            }

            Divider().opacity(0.4)

            updateToggle(
                title: tr("自动检查更新", "Check for updates automatically"),
                subtitle: tr("打开菜单时定期检查 GitHub Releases", "Periodically check GitHub Releases when the menu opens"),
                isOn: Binding(
                    get: { updater.automaticallyChecks },
                    set: { updater.setAutomaticallyChecks($0) }
                ),
                theme: theme
            )
            updateToggle(
                title: tr("包含测试版本", "Include pre-releases"),
                subtitle: tr("同时检查 GitHub prerelease 版本", "Also check GitHub prerelease versions"),
                isOn: Binding(
                    get: { updater.includesPrereleases },
                    set: { updater.setIncludesPrereleases($0) }
                ),
                theme: theme
            )
            // 安装期间改偏好不会触发重新检查，失败后会继续推荐已取消订阅的版本。
            .disabled(updater.isInstalling)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    private func updateToggle(title: String, subtitle: String,
                              isOn: Binding<Bool>, theme: PanelTheme) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.textPrimary)
                Text(subtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
            }
            Spacer()
            Toggle(title, isOn: isOn)
                .accessibilityLabel(title)
                .toggleStyle(.switch)
                .tint(theme.statusHealthy)
                .scaleEffect(0.78)
                .labelsHidden()
        }
    }

    @ViewBuilder
    private func updateStatus(_ theme: PanelTheme) -> some View {
        switch updater.state {
        case .idle:
            Label(tr("尚未检查更新", "Not checked yet"), systemImage: "clock.fill")
                .foregroundStyle(theme.textTertiary)
        case .upToDate:
            Label(tr("已是最新版", "Up to date"), systemImage: "checkmark.circle.fill")
                .foregroundStyle(theme.statusHealthy)
        case .updateAvailable:
            let version = updater.latestVersion ?? ""
            Label(tr("发现新版本 v\(version)", "New version v\(version) available"), systemImage: "arrow.down.circle.fill")
                .foregroundStyle(theme.statusHealthy)
        case .failed:
            EmptyView()
        }
    }

    private var updateInstallFailed: Bool {
        if case .failed = updater.installState { return true }
        return false
    }

    private var updateInstallTitle: String {
        switch updater.installState {
        case .downloading: return tr("正在下载…", "Downloading…")
        case .verifying: return tr("正在校验…", "Verifying…")
        case .installing: return tr("正在安装…", "Installing…")
        case .relaunchFailed: return tr("重新启动 Elink AI", "Relaunch Elink AI")
        case .idle, .failed:
            return tr("更新到 v\(updater.latestVersion ?? "最新版") 并重启",
                      "Update to v\(updater.latestVersion ?? "latest") and Relaunch")
        }
    }

    private func settingsHeader(_ theme: PanelTheme, icon: String, color: Color,
                                title: String, subtitle: String) -> some View {
        HStack(spacing: 8) {
            ZStack {
                Circle().fill(color)
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(theme.textPrimary)
                Text(subtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
            }
            Spacer()
        }
    }
}

/// 列表行末尾的图标按钮。
///
/// 与 `DestructiveButton` 分开是因为它们回答的不是同一个问题：那个是设置页里一段
/// 独立操作的主按钮，理应显眼且占满半行；这个挂在一行内容的末尾，行的主体是内容
/// 本身，动作要退到后面去。破坏性的提示交给悬停时的红色和之后的二次确认，常态
/// 不喊——一列常驻的红按钮会让整节看起来像是在推销删除。
private struct RowIconButton: View {
    let icon: String
    let theme: PanelTheme
    let label: String
    let hint: String
    var hoverColor: Color?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let accent = hoverColor ?? theme.statusCritical
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(hovering ? accent : theme.textTertiary)
                .frame(width: 20, height: 20)
                .background(
                    Circle().fill(hovering ? accent.opacity(0.12) : .clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: hovering)
        .onHover { hovering = $0 }
        .accessibilityLabel(label)
        .accessibilityHint(hint)
    }
}

private struct DestructiveButton: View {
    let title: String
    let icon: String
    let theme: PanelTheme
    let hint: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(hovering ? theme.accentForeground : theme.statusCritical)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
                Capsule().fill(
                    hovering ? theme.statusCritical : theme.statusCritical.opacity(theme.dark ? 0.13 : 0.07)
                )
            )
            .overlay(Capsule().stroke(theme.statusCritical.opacity(0.42), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: hovering)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityHint(hint)
    }
}

private struct UpdateCheckButton: View {
    let checking: Bool
    let theme: PanelTheme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if checking {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                        .frame(width: 12, height: 12)
                        .tint(.white)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                }
                Text(checking ? tr("正在检查…", "Checking…") : tr("检查更新", "Check for Updates"))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
                Capsule().fill(
                    LinearGradient(
                        colors: hovering
                            ? [theme.statusHealthy.opacity(0.88), theme.statusHealthy]
                            : [theme.statusHealthy, theme.statusHealthy.opacity(0.82)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
            )
            .scaleEffect(hovering && !checking ? 1.008 : 1)
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: hovering)
        .onHover { hovering = $0 }
    }
}
