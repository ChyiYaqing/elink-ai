import SwiftUI

/// 服务器页：KiwiVM 面板上那一屏，加上用户自己添加的 SSH 服务器。
///
/// 比 `MeshDetailView` 简单得多，因为这里没有历史——KiwiVM 给的是当下的读数，
/// 没有可画的曲线，也就没有窗口选择和时间轴。
struct VpsDetailView: View {
    @ObservedObject var monitor: KiwiVMMonitor
    @ObservedObject var ssh: SSHServerMonitor = SSHServerMonitor()
    @ObservedObject var terminals: SSHTerminalSessions = SSHTerminalSessions()
    /// 正在显示哪一台的终端；为空时显示卡片
    var terminalServerID: Binding<String?> = .constant(nil)
    /// 所在窗口是否可见；不可见时不轮询 SSH 服务器
    var active = true
    let theme: PanelTheme
    /// (veid, 新名字)。名字只存在本机，改它不需要再问 KiwiVM。
    let onRename: (String, String) -> Void
    var onOpenSettings: (() -> Void)? = nil
    var layout: WorkspaceLayoutStyle = .compact
    let onBack: () -> Void
    @State private var renamingVeid: String?
    @State private var labelDraft = ""
    @FocusState private var labelFocused: Bool
    @State private var polling = PagePolling()
    @State private var editing: SSHServer?
    @State private var pendingRemoval: SSHServer?
    @State private var removalError: String?

    var visibleServers: [VpsSnapshot] { monitor.configured ? monitor.servers : [] }

    var emptyStateTitle: String? {
        if !monitor.configured {
            return ssh.servers.isEmpty ? tr("尚未配置服务器", "No servers configured") : nil
        }
        guard visibleServers.isEmpty else { return nil }
        // 下面还有 SSH 卡片时，要说清楚是哪一边没有读数
        let source = ssh.servers.isEmpty ? "" : "KiwiVM · "
        if !monitor.failures.isEmpty { return source + tr("首次读取失败", "Initial reading failed") }
        return source + tr("等待第一次读取…", "Waiting for the first reading…")
    }

    var initialFailureNotice: String? {
        guard monitor.configured, visibleServers.isEmpty,
              let failure = monitor.failures.sorted(by: { $0.key < $1.key }).first?.value else { return nil }
        return VpsCard.notice(for: nil, failure: failure)
    }

    var headerSubtitle: String? {
        guard ssh.servers.isEmpty else { return mixedSubtitle }
        guard !visibleServers.isEmpty else { return nil }
        return VpsCard.subtitle(total: visibleServers.count,
                                running: visibleServers.filter(\.isRunning).count,
                                updatedAt: monitor.updatedAt)
    }

    /// KiwiVM 按「在运行且读得到」计入在线，与 SSH 的在线是同一个意思。
    private var mixedSubtitle: String {
        let statuses = ssh.servers.map { SSHServerCard.status(reading: ssh.readings[$0.id], failure: ssh.failures[$0.id]) }
        let failures = monitor.configured ? monitor.failures : [:]
        return Self.summary(total: ssh.servers.count + Set(visibleServers.map(\.veid)).union(failures.keys).count,
                            online: statuses.filter { $0 == .online }.count
                                + visibleServers.filter { $0.isRunning && failures[$0.veid] == nil }.count,
                            connecting: statuses.filter { $0 == .connecting }.count,
                            failed: statuses.filter { $0 == .failed }.count + failures.count)
    }

    static func summary(total: Int, online: Int, connecting: Int, failed: Int) -> String {
        let head = tr("\(total) 台", "\(total) server(s)")
        if online == total { return head + tr(" · 均在线", " · all online") }
        let stopped = total - online - connecting - failed
        return head + tr(" · \(online) 台在线", " · \(online) online")
            + (connecting > 0 ? tr(" · \(connecting) 台连接中", " · \(connecting) connecting") : "")
            + (failed > 0 ? tr(" · \(failed) 台读取失败", " · \(failed) failed") : "")
            + (stopped > 0 ? tr(" · \(stopped) 台未运行", " · \(stopped) not running") : "")
    }

    var body: some View {
        if let server = ssh.servers.first(where: { $0.id == terminalServerID.wrappedValue }),
           terminals.states[server.id] != nil {
            SSHTerminalPage(server: server, terminals: terminals, theme: theme) {
                terminalServerID.wrappedValue = nil
                // 已经结束又看过了，下次点就直接重新连
                if !terminals.isLive(server.id) { terminals.close(server.id) }
            }
        } else {
            cards
        }
    }

    private var cards: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    if let emptyStateTitle {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(emptyStateTitle)
                                .font(.system(size: 11))
                                .foregroundStyle(theme.textSecondary)
                            if !monitor.configured {
                                Text(tr("添加一台能用 SSH 登录的服务器，或在设置中填写 KiwiVM 的 VM ID 和 API key。",
                                        "Add any server you can reach over SSH, or enter a KiwiVM VM ID and API key in Settings."))
                                    .font(.system(size: 11))
                                    .foregroundStyle(theme.textTertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                                HStack(spacing: 8) {
                                    PillButton(title: tr("添加 SSH 服务器", "Add SSH Server"), icon: "plus",
                                               theme: theme, action: addServer)
                                    if let onOpenSettings {
                                        PillButton(title: tr("KiwiVM 设置", "KiwiVM Settings"), icon: "gearshape.fill",
                                                   theme: theme, action: onOpenSettings)
                                    }
                                }
                            } else if let initialFailureNotice {
                                Text(initialFailureNotice)
                                    .font(.system(size: 11))
                                    .foregroundStyle(theme.statusWarning)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let onOpenSettings {
                                    PillButton(title: tr("前往设置", "Open Settings"), icon: "gearshape.fill",
                                               theme: theme, action: onOpenSettings)
                                }
                            }
                        }
                        .padding(.vertical, ssh.servers.isEmpty ? 24 : 0)
                    }
                    let servers = Group {
                        ForEach(visibleServers, id: \.veid) { server in
                            serverBlock(server)
                        }
                        ForEach(ssh.servers) { server in
                            SSHServerCard(server: server, reading: ssh.readings[server.id],
                                          failure: ssh.failures[server.id], theme: theme,
                                          loginLabel: server.loginLabel(among: ssh.servers),
                                          terminalOpen: terminals.states[server.id] != nil,
                                          onOpenTerminal: {
                                              // 在后台断开的先给看最后的画面，由用户决定要不要重连
                                              if terminals.states[server.id] == nil { terminals.open(server) }
                                              terminalServerID.wrappedValue = server.id
                                          },
                                          onEdit: { editing = server }, onDelete: { pendingRemoval = server })
                        }
                    }
                    if layout == .regular {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 16, alignment: .top)],
                                  spacing: 16) {
                            servers
                        }
                        .padding(visibleServers.isEmpty && ssh.servers.isEmpty ? 0 : 16)
                        .listSurface(theme)
                    } else {
                        servers
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(layout == .regular ? 0 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // 点进来常常正是因为怀疑出了问题，先补一轮；守卫在 monitor 里，不会变成连发。
        .onAppear {
            monitor.refreshIfStale()
            setPolling(active)
        }
        .onChange(of: active, perform: setPolling)
        .onDisappear { setPolling(false) }
        .sheet(item: $editing) { server in
            SSHServerEditor(model: SSHServerEditorModel(server: server, runTest: { ssh.test($0, completion: $1) },
                                                        onSave: ssh.save),
                            isNew: !ssh.servers.contains { $0.id == server.id }, theme: theme,
                            onClose: { editing = nil })
        }
        .alert(tr("删除这台服务器？", "Delete this server?"),
               isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
               presenting: pendingRemoval) { server in
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("删除", "Delete"), role: .destructive) { remove(server) }
        } message: { server in
            let address = [server.address, server.loginLabel(among: ssh.servers)].compactMap { $0 }.joined(separator: " · ")
            Text(tr("\(server.name)（\(address)）\n只会删除保存的登录信息，服务器本身不受影响。开启服务器同步时，其他设备上的也会一起删除。",
                    "\(server.name) (\(address))\nOnly the saved login details are deleted. The server itself is untouched. With server sync on, it is removed from your other devices too."))
        }
        .alert(tr("没有删除成功", "Could not delete"),
               isPresented: Binding(get: { removalError != nil }, set: { if !$0 { removalError = nil } })) {
        } message: {
            Text(removalError ?? "")
        }
    }

    private func setPolling(_ visible: Bool) {
        polling.update(visible: visible, start: ssh.start, stop: ssh.stop)
    }

    private func addServer() {
        editing = SSHServer(name: "", host: "", user: "")
    }

    private func remove(_ server: SSHServer) {
        do {
            try ssh.remove(id: server.id)
        } catch {
            removalError = (error as? SSHFailure).map { SSHServerCard.notice(for: $0, server: server) }
                ?? error.localizedDescription
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if layout == .compact {
                PillButton(title: tr("返回", "Back"), icon: "chevron.left", theme: theme, action: onBack)
                Text(tr("服务器", "Servers"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                Spacer()
            }
            if let headerSubtitle {
                Text(headerSubtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(2)
            }
            if layout == .regular {
                Spacer(minLength: 0)
                if !ssh.servers.isEmpty {
                    PillButton(title: tr("立即读取", "Read Now"), icon: "arrow.clockwise", theme: theme) {
                        ssh.refresh()
                        monitor.refreshIfStale()
                    }
                    .fixedSize()
                }
                PillButton(title: tr("添加服务器", "Add Server"), icon: "plus", theme: theme, action: addServer)
                    .fixedSize()
            }
        }
    }

    private func serverBlock(_ server: VpsSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if renamingVeid == server.veid {
                    TextField(tr("名称", "Name"), text: $labelDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, weight: .semibold))
                        .frame(maxWidth: 160)
                        .focused($labelFocused)
                        .onSubmit { commitRename(server.veid) }
                        .onExitCommand { renamingVeid = nil }
                        // 点到别处也算确认：留着一个没人管的输入框比悄悄保存更让人困惑。
                        .onChange(of: labelFocused) { focused in
                            if !focused { commitRename(server.veid) }
                        }
                } else {
                    Text(server.label)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(theme.textPrimary)
                    Button {
                        labelDraft = server.label
                        renamingVeid = server.veid
                        labelFocused = true
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(theme.textTertiary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tr("重命名 \(server.label)", "Rename \(server.label)"))
                }
                Text(server.plan)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
                Spacer(minLength: 0)
                StateBadge(text: VpsCard.stateText(server.state),
                           color: VpsCard.stateColor(server.state, theme: theme))
            }

            if let notice = VpsCard.notice(for: server, failure: monitor.failures[server.veid]) {
                Text(notice)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.statusWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                bar(tr("内存", "RAM"), server.memory)
                bar(tr("Swap", "Swap"), server.swap)
                bar(tr("磁盘", "Disk"), server.disk)
                bar(tr("流量", "Data"), server.bandwidth,
                    footnote: bandwidthFootnote(server))
            }

            let metadata = VStack(alignment: .leading, spacing: 4) {
                field(tr("物理位置", "Location"), server.location)
                field(tr("Node ID", "Node ID"), [server.nodeAlias, server.nodeIP]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                field(tr("VM ID", "VM ID"), server.veid)
                field(tr("公网 IP", "Public IP"), server.ipAddresses.joined(separator: ", "))
                field(tr("SSH 端口", "SSH Port"),
                      server.sshPort.map(String.init) ?? tr("不可用", "unavailable"))
                field(tr("操作系统", "Operating system"), server.os)
                field(tr("主机名", "Hostname"), server.hostname)
                field(tr("负载", "Load"), server.loadAverage ?? "")
                if layout == .regular {
                    field(tr("流量倍率", "Traffic multiplier"), String(format: "%g×", server.bandwidthMultiplier))
                }
            }
            if layout == .regular {
                DisclosureGroup(tr("服务器信息", "Server details")) { metadata.padding(.top, 8) }
                    .font(.caption.weight(.semibold))
            } else {
                metadata
            }

            PanelDivider(theme: theme)
            let reset = server.bandwidthResetAt.map { Text(tr("流量 \(Self.resetText($0))", "Data \(Self.resetText($0))")) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(server.location)
                    Spacer(minLength: 0)
                    reset
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(server.location)
                    reset
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(size: 11))
            .foregroundStyle(theme.textTertiary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    /// 先清掉编辑态再回调：失焦也会走到这里，守卫保证回车 + 失焦只保存一次，
    /// Esc 取消后的那次失焦什么也不做。
    private func commitRename(_ veid: String) {
        guard renamingVeid == veid else { return }
        renamingVeid = nil
        let current = monitor.servers.first { $0.veid == veid }?.label
        guard labelDraft.trimmingCharacters(in: .whitespacesAndNewlines) != current else { return }
        onRename(veid, labelDraft)
    }

    @ViewBuilder
    private func bar(_ label: String, _ pair: VpsUsagePair?, footnote: String? = nil) -> some View {
        UsageBarRow(label: label, percent: pair?.usedPercent,
                    value: pair.map(VpsFormat.pair) ?? tr("无读数", "no reading"), theme: theme)
        if let footnote {
            Text(footnote)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.textTertiary)
                .padding(.leading, 52)
                .padding(.top, -4)
                // 占一整行，但不撑宽各列
                .gridCellUnsizedAxes(.horizontal)
        }
    }

    private func bandwidthFootnote(_ server: VpsSnapshot) -> String? {
        var parts: [String] = []
        // 倍率不等于 1 时必须说出来，否则用户会拿这个配额去除自己实际传输的字节。
        if server.bandwidthMultiplier != 1 {
            let rate = server.bandwidthMultiplier == server.bandwidthMultiplier.rounded()
                ? String(format: "%.0f", server.bandwidthMultiplier)
                : String(format: "%g", server.bandwidthMultiplier)
            parts.append(tr("按 \(rate) 倍计费", "billed at \(rate)× the transferred volume"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func field(_ label: String, _ value: String) -> some View {
        if !value.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
                    .frame(width: 72, alignment: .leading)
                Text(value)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
    }

    /// 重置日既要给日期也要给剩余天数：日期回答「什么时候」，天数回答「还来不来得及」，
    /// 而后者才是看这一行的原因。
    static func resetText(_ date: Date, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: AppLanguage.resolved == .chinese ? "zh_CN" : "en_US")
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        let day = formatter.string(from: date)
        let days = Calendar.current.dateComponents([.day], from: now, to: date).day ?? 0
        if days < 0 { return tr("\(day) 已重置", "reset on \(day)") }
        if days == 0 { return tr("今天重置", "resets today") }
        return tr("\(day) 重置 · 还有 \(days) 天", "resets \(day) · \(days) days left")
    }
}

/// 页面可见期间的一次轮询登记。监控器按引用计数，重复的出现或可见通知不能多记，
/// 页面没收到消失通知就被释放时也要补上那次停止。
final class PagePolling {
    private var stop: (() -> Void)?

    func update(visible: Bool, start: () -> Void, stop: @escaping () -> Void) {
        if visible, self.stop == nil {
            self.stop = stop
            start()
        } else if !visible {
            self.stop?()
            self.stop = nil
        }
    }

    deinit { stop?() }
}
