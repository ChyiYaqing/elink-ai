import AppKit
import SwiftUI

enum ClaudeCredentialState {
    case automatic
    case configured
    case invalid
    case unavailable
}

final class PanelModel: ObservableObject {
    @Published var claude = AgentStatus()
    @Published var codex = AgentStatus()
    @Published var gemini = AgentStatus()
    @Published var localAccounts = UsageFetcher.LocalAccounts()
    @Published var claudeCost: CostSummary?
    @Published var codexCost: CostSummary?
    @Published var geminiCost: CostSummary?
    @Published var updatedText = tr("用量更新中…", "Updating usage…")
    @Published var previewImage: NSImage?
    @Published var deviceSummary = tr("正在连接设备…", "Connecting to device…")
    @Published var deviceBadge = tr("连接中", "Connecting")
    @Published var deviceHealthy = false
    @Published var mode = "dashboard"
    /// 屏幕此刻停在设备监控页（空闲填充页）上，而不是用量面板。
    @Published var showsMonitor = false
    @Published var busy = false
    @Published var refreshingUsage = false
    @Published var pendingOverviewSection: WorkspaceSection?
    @Published var overlay: PanelOverlay = .none {
        didSet {
            guard case .session = oldValue else { return }
            if case .session = overlay { return }
            onCloseSessionInspection?()
        }
    }
    /// 本机出口的 NAT 观测，由 LinkMonitor 经 AppRuntime 同步过来
    @Published var natObservation: StunObservation?
    @Published var natUnavailable = false
    @Published var lighthouseURL = ""
    var onSaveLighthouse: ((String) -> Void)?
    /// 只带 veid 与显示名。api_key 永远不进面板模型——UI 从不需要回显它。
    @Published var vpsServers: [(veid: String, label: String)] = []
    @Published var vpsSaving = false
    var onSaveVPS: ((String, String, String, @escaping (Bool) -> Void) -> Void)?
    var onRemoveVPS: ((String) -> Void)?
    var onRenameVPS: ((String, String) -> Void)?
    @Published var launchAtLogin = false
    @Published var deviceHost = ""
    @Published var bridgeAddress = ""
    @Published var deviceConnectionEnabled = true
    @Published var settingsMessage: String?
    @Published var agentSessions: [AgentSession] = []
    @Published var agentSessionsEnabled = true
    @Published var claudeCredentialState: ClaudeCredentialState = .automatic
    @Published var claudeCredentialValidating = false
    @Published var language: AppLanguage = AppLanguage.current
    @Published var theme: AppTheme = AppTheme.current
    @Published var panelMaxHeight: CGFloat = 700

    var onSetMode: ((String) -> Void)?
    var onDeviceRefresh: ((String) -> Void)?
    var onOpenSettings: ((SettingsSection?) -> Void)?
    var onOpenCloudAccount: (() -> Void)?
    var onRefreshAll: (() -> Void)?
    var onSaveHost: ((String) -> Void)?
    var onSetDeviceConnectionEnabled: ((Bool) -> Void)?
    var onAutoPair: (() -> Void)?
    var onPointHere: (() -> Void)?
    var onCopyBridgeAddress: (() -> Void)?
    var onOpenDeviceStatus: (() -> Void)?
    var onSetAgentSessionsEnabled: ((Bool) -> Void)?
    var onInspectSession: ((AgentSession, AnyHashable, @escaping (SessionInspection) -> Void) -> Void)?
    var onCloseSessionInspection: (() -> Void)?
    var onSaveClaudeToken: ((String, @escaping (Bool) -> Void) -> Void)?
    var onRemoveClaudeToken: (() -> Bool)?

    // 兼容现有绑定。旧页面的关闭回调不能关掉后来打开的页面。
    var showReceipt: Bool {
        get { overlay == .receipt }
        set { setOverlay(.receipt, visible: newValue) }
    }

    var showMesh: Bool {
        get { overlay == .mesh }
        set { setOverlay(.mesh, visible: newValue) }
    }

    var showVPS: Bool {
        get { overlay == .vps }
        set { setOverlay(.vps, visible: newValue) }
    }

    private func setOverlay(_ page: PanelOverlay, visible: Bool) {
        if visible { overlay = page }
        else if overlay == page { overlay = .none }
    }

    var statsProvider: String? {
        get {
            if case let .stats(provider) = overlay { return provider }
            return nil
        }
        set {
            if let newValue { overlay = .stats(provider: newValue) }
            else if case .stats = overlay { overlay = .none }
        }
    }

    var inspectedSession: AgentSession? {
        get {
            if case let .session(session) = overlay { return session }
            return nil
        }
        set {
            if let newValue { overlay = .session(newValue) }
            else if case .session = overlay { overlay = .none }
        }
    }

    var showGeminiCard: Bool {
        gemini.accounts?.isEmpty == false
            || gemini.state != "offline"
            || gemini.primary.percent != nil
            || gemini.weekly.percent != nil
            || gemini.tokensToday > 0
            || gemini.error != nil
    }

    var canRemoveClaudeCredential: Bool {
        claudeCredentialState == .configured || claudeCredentialState == .invalid
    }
}

struct UsagePanelView: View {
    @ObservedObject var model: PanelModel
    @ObservedObject var cluster: ClusterManager
    @ObservedObject private var cloud: CloudAccount
    @ObservedObject var mesh: MeshMonitor
    @ObservedObject var kiwi: KiwiVMMonitor
    @Environment(\.colorScheme) private var scheme
    @AppStorage(AppTheme.Appearance.defaultsKey) private var appearance = AppTheme.Appearance.auto

    init(model: PanelModel, cluster: ClusterManager, mesh: MeshMonitor, kiwi: KiwiVMMonitor) {
        self.model = model
        self.cluster = cluster
        self.cloud = cluster.cloud
        self.mesh = mesh
        self.kiwi = kiwi
    }

    var body: some View {
        let theme = PanelTheme(appearance.scheme ?? scheme, model.theme)
        VStack(spacing: 12) {
            header(theme)
            // 详情页作为覆盖层，保持面板尺寸稳定，避免弹窗因高度突变而跳位
            ZStack(alignment: .top) {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 12) {
                            // fixedSize 让 HStack 取最高卡片的高度，卡片再撑满对齐
                            HStack(alignment: .top, spacing: 10) {
                                ProviderCard(name: "Claude", pet: PixelPet.claude,
                                             accent: PanelTheme.claudeColor(dark: theme.dark),
                                             status: model.claude, theme: theme,
                                             localAccount: model.localAccounts.claude.map {
                                                 (tr("本机 Claude Code 配置", "Local Claude Code profile"), $0)
                                             },
                                             cost: model.claudeCost) {
                                    Log.user("open Claude usage statistics")
                                    withAnimation(.easeOut(duration: 0.2)) { model.statsProvider = "claude" }
                                }
                                ProviderCard(name: "Codex", pet: PixelPet.codex,
                                             accent: PanelTheme.codexColor(dark: theme.dark),
                                             status: model.codex, theme: theme,
                                             cost: model.codexCost) {
                                    Log.user("open Codex usage statistics")
                                    withAnimation(.easeOut(duration: 0.2)) { model.statsProvider = "codex" }
                                }
                                if model.showGeminiCard {
                                    ProviderCard(name: "Gemini", pet: PixelPet.gemini,
                                                 accent: PanelTheme.geminiColor(dark: theme.dark),
                                                 status: model.gemini, theme: theme,
                                                 localAccount: model.localAccounts.antigravity.map {
                                                     (tr("本机 Antigravity 登录", "Local Antigravity login"), $0)
                                                 },
                                                 cost: model.geminiCost, primaryIsFiveHour: false) {
                                        Log.user("open Gemini usage statistics")
                                        withAnimation(.easeOut(duration: 0.2)) { model.statsProvider = "gemini" }
                                    }
                                }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .id(WorkspaceSection.overview)
                            if model.agentSessionsEnabled && !model.agentSessions.isEmpty {
                                AgentSessionsCard(sessions: model.agentSessions, theme: theme) { session in
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        model.inspectedSession = session
                                    }
                                }
                                .id(WorkspaceSection.sessions)
                            }
                            if kiwi.configured {
                                VpsCard(monitor: kiwi, theme: theme) {
                                    Log.user("open vps detail")
                                    withAnimation(.easeOut(duration: 0.2)) { model.showVPS = true }
                                }
                            }
                            meshCard(theme)
                            if model.deviceConnectionEnabled || overlayVisible {
                                deviceCard(theme)
                                    .id(WorkspaceSection.screen)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .onAppear { focusPendingOverviewSection(using: proxy) }
                    .onChange(of: model.pendingOverviewSection) { _ in focusPendingOverviewSection(using: proxy) }
                    .onChange(of: model.overlay) { overlay in
                        if overlay == .none { focusPendingOverviewSection(using: proxy) }
                    }
                }
                .opacity(overlayVisible ? 0 : 1)
                .allowsHitTesting(!overlayVisible)
                switch model.overlay {
                case .none:
                    EmptyView()
                case let .stats(provider):
                    statsCard(provider, theme)
                        .transition(.opacity)
                case .receipt:
                    ReceiptView(theme: theme, clusterEnabled: cluster.enabled) {
                        Log.user("close usage receipt")
                        withAnimation(.easeOut(duration: 0.2)) { model.showReceipt = false }
                    }
                    .glassCard(theme)
                    .transition(.opacity)
                case .mesh:
                    meshDetail(theme)
                        .transition(.opacity)
                case .vps:
                    VpsDetailView(monitor: kiwi, theme: theme, onRename: { veid, label in
                        model.onRenameVPS?(veid, label)
                    }, onOpenSettings: {
                        model.onOpenSettings?(.network)
                    }) {
                        Log.user("close vps detail")
                        withAnimation(.easeOut(duration: 0.2)) { model.showVPS = false }
                    }
                    .transition(.opacity)
                case let .session(session):
                    SessionDetailView(
                        session: activeInspectedSession(session),
                        theme: theme,
                        loadInspection: { target, completion in
                            if let loader = model.onInspectSession {
                                loader(target, UISurfaceID.popover, completion)
                            } else {
                                DispatchQueue.global(qos: .userInitiated).async {
                                    let res = SessionScanner.inspectFile(
                                        URL(fileURLWithPath: target.id),
                                        kind: target.kind,
                                        fallbackModel: target.model,
                                        mtime: target.lastModified
                                    )
                                    DispatchQueue.main.async { completion(res) }
                                }
                            }
                        },
                        onBack: {
                            Log.user("close session detail")
                            withAnimation(.easeOut(duration: 0.2)) { model.inspectedSession = nil }
                        }
                    )
                    .glassCard(theme)
                    .transition(.opacity)
                }
            }
            footer(theme)
        }
        .padding(16)
        .frame(width: model.showGeminiCard ? 648 : 440)
        .frame(maxHeight: model.panelMaxHeight)
        .background(theme.backgroundGradient)
        .environment(\.colorScheme, appearance.scheme ?? scheme)
    }

    private func focusPendingOverviewSection(using proxy: ScrollViewProxy) {
        guard model.overlay == .none, let section = model.pendingOverviewSection else { return }
        model.pendingOverviewSection = nil
        DispatchQueue.main.async { proxy.scrollTo(section, anchor: .top) }
    }

    private func activeInspectedSession(_ current: AgentSession) -> AgentSession {
        for root in model.agentSessions {
            if root.id == current.id { return root }
            if let child = root.children.first(where: { $0.id == current.id }) { return child }
        }
        return current
    }

    /// 设置、用量统计、对账单、Nebula、VPS、会话详情几页互斥，都盖在主列表上。
    var overlayVisible: Bool { model.overlay != .none }

    private func header(_ theme: PanelTheme) -> some View {
        HStack(spacing: 10) {
            Group {
                if let logo = AppLogo.image {
                    Image(nsImage: logo)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                } else {
                    RoundedRectangle(cornerRadius: 8).fill(theme.accentGradient)
                }
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("Elink AI")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundStyle(theme.textPrimary)
                Text(model.updatedText)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
            }
            Spacer()
            if cloud.needsLogin {
                PillButton(title: tr("重新登录", "Sign In"), icon: "person.crop.circle.badge.exclamationmark", theme: theme) {
                    model.onOpenSettings?(.accounts)
                }
                .disabled(overlayVisible)
            } else if cluster.enabled {
                StateBadge(
                    text: tr("\(max(1, cluster.nodes.filter { $0.isOnline() }.count))/\(max(1, cluster.nodes.count)) 台",
                             "\(max(1, cluster.nodes.filter { $0.isOnline() }.count))/\(max(1, cluster.nodes.count)) Hosts"),
                    color: cluster.nodes.allSatisfy { $0.isOnline() }
                        ? theme.statusHealthy : theme.statusWarning
                )
            }
            PillButton(title: tr("对账单", "Receipt"), icon: "printer", theme: theme) {
                Log.user("open usage receipt")
                withAnimation(.easeOut(duration: 0.2)) { model.showReceipt = true }
            }
            .disabled(overlayVisible)
            PillButton(title: model.refreshingUsage ? tr("刷新中", "Refreshing") : tr("刷新", "Refresh"),
                       icon: "arrow.clockwise", theme: theme) {
                model.onRefreshAll?()
            }
            .disabled(model.refreshingUsage)
        }
    }

    private func deviceCard(_ theme: PanelTheme) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "display")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.textSecondary)
                Text(tr("电子纸屏幕", "E-Paper Screen"))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.textPrimary)
                Spacer()
                StateBadge(text: model.deviceBadge,
                           color: model.deviceHealthy ? theme.statusHealthy : theme.statusWarning)
            }
            if let image = model.previewImage {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.glassBorder, lineWidth: 1))
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(theme.progressTrack)
                    .frame(height: 140)
                    .overlay(
                        Text(tr("等待设备画面…", "Waiting for device screen…"))
                            .font(.system(size: 10))
                            .foregroundStyle(theme.textTertiary)
                    )
            }
            if model.showsMonitor {
                // 屏上是监控页时，下面的模式选择器决定的是「切回用量面板后」的排版，
                // 不是此刻屏幕的内容。不说清楚就会以为选择器坏了。
                Text(tr("屏幕空闲中，正显示设备监控页；有 AI 活动时自动切回用量面板。",
                        "Idle: the panel is showing the device monitor and returns to usage when AI activity resumes."))
                    .font(.system(size: 10))
                    .foregroundStyle(theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(spacing: 8) {
                Picker("", selection: Binding(
                    get: { model.mode },
                    set: { model.mode = $0; model.onSetMode?($0) }
                )) {
                    Text(tr("总览", "Overview")).tag("dashboard")
                    Text("Claude").tag("claude")
                    Text("Codex").tag("codex")
                    Text("Gemini").tag("gemini")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .tint(theme.controlAccent)
                .frame(maxWidth: .infinity)
                HStack(spacing: 8) {
                    Spacer()
                    PillButton(title: tr("智能刷新", "Smart Refresh"), icon: "wand.and.stars", theme: theme) {
                        model.onDeviceRefresh?("smart")
                    }
                    PillButton(title: tr("完整刷新", "Full Refresh"), icon: "arrow.triangle.2.circlepath", theme: theme) {
                        model.onDeviceRefresh?("full")
                    }
                }
            }
            .disabled(model.busy)
            Text(model.deviceSummary)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(theme.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .glassCard(theme)
    }

    private func statsCard(_ provider: String, _ theme: PanelTheme) -> some View {
        let title: String
        let pet: [String]
        let accent: Color
        switch provider {
        case "claude":
            title = "Claude"
            pet = PixelPet.claude
            accent = PanelTheme.claudeColor(dark: theme.dark)
        case "gemini":
            title = "Gemini"
            pet = PixelPet.gemini
            accent = PanelTheme.geminiColor(dark: theme.dark)
        default:
            title = "Codex"
            pet = PixelPet.codex
            accent = PanelTheme.codexColor(dark: theme.dark)
        }
        return UsageStatsView(
            provider: provider,
            title: title,
            pet: pet,
            accent: accent,
            theme: theme,
            clusterNodes: cluster.enabled ? cluster.nodes : [],
            onBack: {
                Log.user("close \(title) usage statistics")
                withAnimation(.easeOut(duration: 0.2)) { model.statsProvider = nil }
            }
        )
        .id(provider)
        .glassCard(theme)
    }

    private func meshDetail(_ theme: PanelTheme) -> some View {
        MeshDetailView(mesh: mesh, panel: model, theme: theme) {
            Log.user("close nebula overlay")
            withAnimation(.easeOut(duration: 0.2)) { model.showMesh = false }
        }
        // 和用量统计页同一层外壳：表头也在卡里，两页翻过去边界不跳
        .glassCard(theme)
    }

    // MARK: - Nebula overlay

    /// 微秒是存储单位，因为到同网段主机的 overlay 往返不到一毫秒；亚毫秒保留两位小数，
    /// 否则它们会全都渲染成同一个 "0ms"。
    static func meshLatency(_ micros: Int) -> String {
        let millis = Double(micros) / 1000
        return millis < 10 ? String(format: "%.2fms", millis) : String(format: "%.0fms", millis)
    }

    /// 说出依据而不只是结论：判「隧道坏」是在断言别人的机器没问题，
    /// 而这个断言只因为 lighthouse 够得着本机够不着的那台才立得住。
    static func meshStateText(_ host: MeshHostView) -> String {
        switch host.state {
        case .online: return tr("在线", "online")
        case .tunnelDown:
            guard let rtt = host.lighthouseRttUs else { return tr("隧道未通", "tunnel down") }
            return tr("隧道未通（lighthouse \(meshLatency(rtt))）",
                      "tunnel down (lighthouse \(meshLatency(rtt)))")
        case .offline: return tr("离线", "offline")
        case .unreachable: return tr("不可达，原因未知", "unreachable, cause unknown")
        }
    }

    static func meshStateColor(_ state: MeshState, theme: PanelTheme) -> Color {
        switch state {
        case .online: return theme.statusHealthy
        case .offline: return theme.textTertiary
        case .tunnelDown, .unreachable: return theme.statusWarning
        }
    }

    /// nebula overlay：每一台有证书的设备，以及本机能到达哪些。
    /// 与多机同步刻意分开——那是另一批机器，回答的是另一个问题。
    ///
    /// 卡片只回答「现在几台通」，点开在面板内翻到历史那一页，和点 Claude 卡片进用量
    /// 统计是同一个动作。
    private func meshCard(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                Log.user("open nebula overlay")
                withAnimation(.easeOut(duration: 0.2)) { model.showMesh = true }
            } label: {
                // 紧凑头部：与主列表里的 Agent 会话、电子纸屏幕保持同一套样式。
                // settingsHeader 那种 26pt 彩色圆加副标题是设置页的样式，混进来会让
                // 这张卡比邻居高出一截。
                HStack(spacing: 6) {
                    Image(systemName: "network")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.textSecondary)
                    Text(tr("Nebula 网络", "Nebula Overlay"))
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.textPrimary)
                    Spacer()
                    StateBadge(
                        text: "\(mesh.hosts.filter { $0.state == .online }.count)/\(mesh.hosts.count)",
                        color: mesh.hosts.isEmpty || mesh.hosts.contains { $0.state != .online }
                            ? theme.statusWarning : theme.statusHealthy
                    )
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(theme.textTertiary)
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(tr("Nebula 网络", "Nebula Overlay"))
            .accessibilityHint(tr("展开完整的网格视图", "Opens the full overlay view"))

            VStack(alignment: .leading, spacing: 5) {
                Text(Self.meshSubtitle(
                    total: mesh.hosts.count,
                    reachable: mesh.hosts.filter { $0.state == .online }.count,
                    updatedAt: mesh.updatedAt
                ))
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(theme.textTertiary)
                if !mesh.icmpAvailable {
                    meshNotice(tr("无法打开 ICMP socket，本机可达性暂时测不了",
                                  "No ICMP socket: reachability unavailable on this host"),
                               theme: theme)
                }
                if let notice = Self.meshRosterNotice(configured: mesh.configured,
                                                      reachable: mesh.lighthouseReachable) {
                    meshNotice(notice, theme: theme)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 5)
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }


    /// 名册缺席的两种原因要分开说：没配地址是「去填一个」，连不上是「只能等，先看旧的」。
    /// 合成一句「lighthouse 不可达」会把从没发出过请求的情形说成网络故障。
    static func meshRosterNotice(configured: Bool, reachable: Bool) -> String? {
        guard configured else {
            return tr("未配置 lighthouse 地址，取不到设备清单",
                      "No lighthouse address: no roster to show")
        }
        return reachable ? nil : tr("lighthouse 不可达，显示的是上一次的名册",
                                    "Lighthouse unreachable: showing the last known roster")
    }

    /// 陈旧必须可见。一个 30 秒前的 221ms 和刚测出来的 221ms 长得一模一样，而这块
    /// 面板是用来判断「现在通不通」的——不写出数据年龄，旧数据就会冒充实时数据。
    static func meshSubtitle(total: Int, reachable: Int, updatedAt: Date?,
                             now: Date = Date()) -> String {
        let head = tr("\(total) 台设备 · \(reachable) 台本机可达",
                      "\(total) devices · \(reachable) reachable from here")
        guard let updatedAt else {
            return head + tr(" · 尚未探测", " · not probed yet")
        }
        let age = Int(max(0, now.timeIntervalSince(updatedAt)))
        let ago = age < 60
            ? tr("\(age) 秒前", "\(age)s ago")
            : tr("\(age / 60) 分钟前", "\(age / 60)m ago")
        return head + " · " + ago
    }

    /// 悬停时说明这一个桶，否则说明整段窗口。两者都要标出丢样，因为「平均 1.4ms」
    /// 配上「三分之一探测没回来」是完全不同的一件事。
    static func meshHistorySummary(points: [MeshBucketPoint],
                                   hovered: MeshBucketPoint?) -> String {
        if let hovered {
            let time = DateFormatter.localizedString(from: hovered.bucketAt,
                                                     dateStyle: .none, timeStyle: .short)
            guard let low = hovered.rttMinUs, let high = hovered.rttMaxUs else {
                return tr("\(time) · 全部丢失（\(hovered.samples) 次探测）",
                          "\(time) · all lost (\(hovered.samples) probes)")
            }
            let range = low == high
                ? meshLatency(low)
                : "\(meshLatency(low))–\(meshLatency(high))"
            guard hovered.lostSamples > 0 else {
                return tr("\(time) · \(range)", "\(time) · \(range)")
            }
            return tr("\(time) · \(range) · 丢 \(hovered.lostSamples)/\(hovered.samples)",
                      "\(time) · \(range) · \(hovered.lostSamples)/\(hovered.samples) lost")
        }
        let samples = points.reduce(0) { $0 + $1.samples }
        guard samples > 0 else { return tr("暂无历史数据", "No history yet") }
        let lost = points.reduce(0) { $0 + $1.lostSamples }
        let lows = points.compactMap(\.rttMinUs)
        let highs = points.compactMap(\.rttMaxUs)
        guard let low = lows.min(), let high = highs.max() else {
            return tr("\(samples) 次探测全部丢失", "all \(samples) probes lost")
        }
        let head = tr("\(meshLatency(low))–\(meshLatency(high)) · \(samples) 次探测",
                      "\(meshLatency(low))–\(meshLatency(high)) · \(samples) probes")
        guard lost > 0 else { return head }
        return head + tr(" · 丢 \(lost)", " · \(lost) lost")
    }

    private func meshNotice(_ text: String, theme: PanelTheme) -> some View {
        Text(text)
            .font(.system(size: 8, weight: .medium))
            .foregroundStyle(theme.statusWarning)
    }

    /// 陈述事实而非好坏：保端口是端口争抢的前提条件，被改写反而不参与争抢，
    /// 所以两种结果都不加警示色，只有判据本身失效时才需要提醒。
    static func clusterNatDetail(_ value: StunObservation?, unavailable: Bool) -> String? {
        guard let value else {
            return unavailable
                ? tr("STUN 不可达，端口判据暂时失效",
                     "STUN unreachable, port test unavailable")
                : nil
        }
        return value.portPreserved
            ? tr("\(value.externalEndpoint) · 保端口，在争抢池内",
                 "\(value.externalEndpoint) · port-preserving, in contention")
            : tr("\(value.externalEndpoint) · 端口被改写，不参与争抢",
                 "\(value.externalEndpoint) · port rewritten, not in contention")
    }

    static func clusterNodeDetails(_ node: ClusterNodeRecord, isLocal: Bool,
                                   localEndpoint: String?,
                                   peers: [DiscoveredClusterPeer],
                                   stun: StunObservation? = nil,
                                   stunUnavailable: Bool = false) -> [SettingsView.ClusterNodeDetailRow] {
        SettingsView.clusterNodeDetails(node, isLocal: isLocal, localEndpoint: localEndpoint,
                                        peers: peers, stun: stun, stunUnavailable: stunUnavailable)
    }

    private func footer(_ theme: PanelTheme) -> some View {
        HStack(spacing: 8) {
            Spacer()
            CircleIconButton(icon: "gearshape.fill", theme: theme) {
                Log.user("open settings")
                model.onOpenSettings?(nil)
            }
            CircleIconButton(icon: "power", theme: theme) {
                Log.user("quit application")
                Log.flush()
                NSApp.terminate(nil)
            }
        }
    }
}

struct CircleIconButton: View {
    let icon: String
    let theme: PanelTheme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovering ? theme.accentForeground : theme.textSecondary)
                .frame(width: 28, height: 28)
                .background(
                    Circle().fill(hovering ? AnyShapeStyle(theme.accentGradient)
                                           : AnyShapeStyle(theme.glassBackground))
                )
                .overlay(Circle().stroke(theme.glassBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: hovering)
        .onHover { hovering = $0 }
    }
}

enum UsagePresentation {
    enum NoticeKind: Equatable {
        case limit
        case cachedRateLimit
        case failure
    }

    struct Notice: Equatable {
        let kind: NoticeKind
        let text: String
    }

    private static let freshCacheAge: TimeInterval = 10 * 60

    struct QuotaOwner: Equatable {
        let visibleName: String
        let heading: String
        let identityCaption: String?
        let fullName: String
        /// Emails and device names already appear in the heading. Repeating
        /// them on every row leaves too little room for the window title.
        let tagsWindows: Bool

        init(_ account: QuotaAccount?, among accounts: [QuotaAccount] = []) {
            guard let account else {
                visibleName = tr("账号未标识", "Account unknown")
                heading = visibleName
                identityCaption = nil
                fullName = visibleName
                tagsWindows = true
                return
            }
            // Identical labels can occur across paired Macs. The configured ID
            // is safe to show and stays distinct even when the aliases collide.
            visibleName = accounts.contains { $0.id != account.id && $0.label == account.label }
                ? (account.unidentified == true ? "\(account.label) \(account.id.suffix(6))" : account.id)
                : account.label
            heading = account.displayName
            tagsWindows = account.email == nil && account.unidentified != true
            identityCaption = account.unidentified == true
                ? tr("账号未识别", "Account unknown") : nil
            fullName = account.unidentified == true
                ? tr("账号未识别 · \(account.label)", "Account unknown · \(account.label)")
                : "\(account.displayName) · \(account.id)"
        }
    }

    static func quotaResetText(_ minutes: Int?) -> String {
        if let minutes {
            let duration = MenuBarController.formatMinutes(minutes)
            return tr("\(duration) 后重置", "resets in \(duration)")
        }
        return tr("重置时间未知", "Reset time unknown")
    }

    static func missingPrimaryText(_ status: AgentStatus, primaryIsFiveHour: Bool = true) -> String {
        if status.weekly.percent != nil {
            return primaryIsFiveHour
                ? tr("当前无活跃的 5 小时窗口", "No active 5h window")
                : tr("当前无活跃的主额度窗口", "No active primary window")
        }
        if isRateLimited(status.error) { return tr("用量更新受限，稍后自动重试", "Usage updates are limited, retrying later") }
        return status.error ?? tr("暂无用量数据", "No usage data")
    }

    static func freshnessText(_ status: AgentStatus, now: Date = Date()) -> String? {
        guard let fetchedAt = status.usageFetchedAt else { return nil }
        let age = max(0, Int(now.timeIntervalSince(fetchedAt)))
        let relative = age < 5 ? tr("刚刚", "just now") : tr("\(PreviewPopoverController.formatAge(age))前", "\(PreviewPopoverController.formatAge(age)) ago")
        return status.usageCached ? tr("缓存 · \(relative)", "Cached · \(relative)") : tr("\(relative)更新", "Updated \(relative)")
    }

    static func notice(_ status: AgentStatus, now: Date = Date(),
                       timeZone: TimeZone = .current) -> Notice? {
        guard let error = status.error else { return nil }
        guard status.primary.percent != nil || status.weekly.percent != nil else { return nil }
        guard isRateLimited(error) else {
            return Notice(kind: .failure, text: tr("更新失败 · \(error)", "Update failed · \(error)"))
        }

        let exceededWindows = [status.primary, status.weekly].filter {
            ($0.percent ?? 0) >= 100
        }
        if !exceededWindows.isEmpty {
            let resetAt = exceededWindows.compactMap { window -> Date? in
                if let resetAt = window.resetAt { return resetAt }
                return window.resetMinutes.map { now.addingTimeInterval(TimeInterval($0 * 60)) }
            }.min()
            let suffix = resetAt.map { tr(" · \(clockTime($0, timeZone: timeZone)) 重置", " · resets at \(clockTime($0, timeZone: timeZone))") } ?? ""
            return Notice(kind: .limit, text: tr("已达到用量上限\(suffix)", "Usage limit reached\(suffix)"))
        }

        if status.usageCached,
           let fetchedAt = status.usageFetchedAt,
           max(0, now.timeIntervalSince(fetchedAt)) <= freshCacheAge {
            return nil
        }
        let text = status.usageCached
            ? tr("用量更新受限 · 显示缓存", "Usage updates limited · showing cache")
            : tr("用量更新受限 · 稍后自动重试", "Usage updates limited · retrying later")
        return Notice(kind: .cachedRateLimit, text: text)
    }

    static func isRateLimited(_ error: String?) -> Bool {
        error?.contains("429") == true
    }

    private static func clockTime(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

struct ProviderCard: View {
    let name: String
    let pet: [String]
    let accent: Color
    let status: AgentStatus
    let theme: PanelTheme
    var localAccount: (caption: String, email: String)?
    var cost: CostSummary?
    // Code Assist may report a daily quota while Antigravity reports a 5h pool.
    var primaryIsFiveHour = true
    let onOpenStats: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                PixelPetView(art: pet, color: accent)
                    .frame(width: 28, height: 20)
                Text(name)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.textPrimary)
                Spacer()
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(theme.textTertiary)
                    .opacity(hovering ? 1 : 0)
                StateBadge(text: stateText, color: stateColor)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let localAccount {
                Divider().opacity(0.45)
                HStack(spacing: 4) {
                    Image(systemName: "person.crop.circle")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: localAccount.email)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(localAccount.caption)
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(theme.textSecondary)
                    }
                }
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(accent)
                .help(localAccount.email)
            }
            if let accounts = status.accounts, !accounts.isEmpty {
                ForEach(accounts) { account in
                    let owner = UsagePresentation.QuotaOwner(account, among: accounts)
                    Divider().opacity(0.45)
                    HStack(spacing: 4) {
                        Image(systemName: account.unidentified == true ? "desktopcomputer" : "person.crop.circle")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(owner.heading)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let caption = owner.identityCaption {
                                Text(localAccount == nil ? caption : tr("额度归属未确认", "Quota owner unknown"))
                                    .font(.system(size: 8, weight: .medium))
                                    .foregroundStyle(theme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 2)
                        if accounts.filter({ $0.displayName == account.displayName }).count > 1 {
                            Text(account.id.suffix(6).uppercased())
                                .font(.system(size: 9, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(accent)
                    .help(owner.fullName)
                    quotaSection(account.status, owner: owner)
                }
            } else {
                quotaSection(status, owner: .init(nil))
            }
            if let cost, !cost.isEmpty {
                costSection(cost)
            } else if status.tokensToday > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "number.circle.fill")
                        .font(.system(size: 7))
                    Text(tr("今日 \(UsageFormat.tokens(status.tokensToday)) tokens", "Today \(UsageFormat.tokens(status.tokensToday)) tokens"))
                        .font(.system(size: 9, weight: .medium))
                }
                .foregroundStyle(theme.textSecondary)
            }
            if status.tokensToday > 0 {
                ForEach(status.modelUsageToday, id: \.model) { usage in
                    HStack {
                        Text(usage.model)
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(theme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text(UsageFormat.tokens(usage.tokens))
                            .font(.system(size: 8, weight: .semibold, design: .monospaced))
                            .foregroundStyle(theme.textTertiary)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassCard(theme)
        .scaleEffect(hovering ? 1.015 : 1.0)
        .animation(.easeOut(duration: 0.15), value: hovering)
        .onHover { hovering = $0 }
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onTapGesture(perform: onOpenStats)
    }

    @ViewBuilder
    private func quotaSection(_ status: AgentStatus, owner: UsagePresentation.QuotaOwner) -> some View {
        let primaryLabel = primaryIsFiveHour ? tr("5 小时", "5h") : tr("主额度", "Primary")
        if let percent = status.primary.percent {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("\(Int(percent))")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundStyle(theme.textPrimary)
                    .contentTransition(.numericText())
                    .fixedSize()
                Text("%")
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(theme.textTertiary)
                    .fixedSize()
                Spacer(minLength: 3)
                quotaTitle(primaryLabel, owner: owner)
            }
            UsageBar(percent: percent, theme: theme)
            resetLine(status.primary.resetMinutes)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("—")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundStyle(theme.textTertiary)
                    .fixedSize()
                Spacer(minLength: 3)
                quotaTitle(primaryLabel, owner: owner)
            }
            // 没有活跃窗口时也要占住进度条那一格。两张卡并排，这一段短了
            // 一条进度条的高度，下面的 7 天进度条就会左右错开——一眼看得出来。
            UsageBar(percent: 0, theme: theme).hidden()
            footnote(UsagePresentation.missingPrimaryText(status, primaryIsFiveHour: primaryIsFiveHour))
        }
        if let weekly = status.weekly.percent {
            HStack {
                quotaTitle(tr("7 天", "7d"), owner: owner)
                Spacer(minLength: 3)
                Text("\(Int(weekly))%")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .contentTransition(.numericText())
            }
            UsageBar(percent: weekly, theme: theme)
            resetLine(status.weekly.resetMinutes)
        }
        // 模型作用域的周限额挂在总周额度下面：它们是套在里面的子限额，
        // 「总量还宽裕但 Opus 已经打满」必须能一眼看出来。
        ForEach(status.scopedLimits, id: \.id) { limit in
            if let percent = limit.window.percent {
                HStack {
                    quotaTitle(limit.title, owner: owner)
                    Spacer(minLength: 3)
                    Text("\(Int(percent))%")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .contentTransition(.numericText())
                }
                UsageBar(percent: percent, theme: theme)
                resetLine(limit.window.resetMinutes)
            }
        }
        if status.extraUsage != nil || status.creditBalance != nil {
            extraUsageSection(status.extraUsage, balance: status.creditBalance, owner: owner)
        }
        if let notice = UsagePresentation.notice(status) {
            HStack(spacing: 3) {
                Image(systemName: notice.kind == .limit
                      ? "hourglass"
                      : "exclamationmark.triangle.fill")
                    .font(.system(size: 7))
                Text(notice.text)
                    .font(.system(size: 8, weight: .semibold))
                    .lineLimit(2)
            }
            .foregroundStyle(notice.kind == .failure
                             ? theme.statusWarning
                             : theme.textSecondary)
            .help(status.error ?? notice.text)
        }
        if let freshness = UsagePresentation.freshnessText(status) {
            HStack(spacing: 3) {
                Image(systemName: status.usageCached ? "archivebox.fill" : "clock.fill")
                    .font(.system(size: 7))
                Text(freshness)
                    .font(.system(size: 8, weight: .medium))
            }
            .foregroundStyle(status.usageCached ? theme.statusWarning : theme.textTertiary)
        }
    }

    private func quotaTitle(_ title: String, owner: UsagePresentation.QuotaOwner) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1)
            if owner.tagsWindows {
                Text(owner.visibleName)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(accent.opacity(0.10), in: Capsule())
                    .layoutPriority(1)
            }
        }
        .help("\(title) · \(owner.fullName)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(title) · \(owner.fullName)"))
    }

    /// 额外用量：订阅额度之外按量计费的池子，以及账号上还剩多少积分。
    /// 数已经换算好、单位也跟着数走，这里只负责显示。
    ///
    /// 两者可以各自单独出现：有的账号只有积分余额没有月度上限，反过来也有。
    private func extraUsageSection(_ extra: ExtraUsage?, balance: Double?,
                                   owner: UsagePresentation.QuotaOwner) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider().opacity(0.3)
            if let extra {
                HStack {
                    quotaTitle(tr("额外用量", "Extra usage"), owner: owner)
                    Spacer(minLength: 3)
                    Text(tr("已用 \(Int(extra.percent))%", "\(Int(extra.percent))% used"))
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(theme.textSecondary)
                }
                UsageBar(percent: extra.percent, theme: theme)
                let pair = UsageFormat.amountPair(extra.used, extra.limit, unit: extra.unit)
                Text(tr("本月：\(pair)", "This month: \(pair)"))
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
            }
            if let balance {
                HStack {
                    quotaTitle(tr("积分余额", "Credit balance"), owner: owner)
                    Spacer(minLength: 3)
                    Text(UsageFormat.credits(balance))
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(theme.textTertiary)
                }
            }
        }
    }

    /// 成本。是「同样的量走官方 API 要花多少」的折算，不是账单——订阅额度内
    /// 并不按 token 收费，措辞必须守住这个口径。
    private func costSection(_ cost: CostSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Divider().opacity(0.3)
            HStack(spacing: 3) {
                Text(tr("成本", "Cost"))
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.textPrimary)
                Text(tr("API 等价", "API-equivalent"))
                    .font(.system(size: 7, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
                Spacer()
                if cost.hasUnpriced {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 7))
                        .foregroundStyle(theme.statusWarning)
                        .help(tr("有模型没有定价，未计入金额", "Some models have no pricing and are not counted"))
                }
            }
            costLine(tr("今日", "Today"), cost: cost.todayCost, tokens: cost.todayTokens)
            costLine(tr("近 30 天", "Last 30 days"), cost: cost.monthCost, tokens: cost.monthTokens)
        }
    }

    private func costLine(_ label: String, cost: Double, tokens: Int) -> some View {
        HStack(spacing: 3) {
            Text("\(label):")
                .font(.system(size: 8, weight: .medium))
                .foregroundStyle(theme.textTertiary)
            Text("\(UsageStats.costText(cost)) · \(UsageFormat.tokens(tokens)) tokens")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
            Spacer(minLength: 0)
        }
    }

    private func resetLine(_ minutes: Int?) -> some View {
        footnote(UsagePresentation.quotaResetText(minutes))
    }

    /// 进度条底下那行小字。重置时间和「没有活跃窗口」都走这里：它们是同一类信息，
    /// 也必须是同一个高度，否则两张卡的 7 天区块对不齐。
    private func footnote(_ text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "clock.fill").font(.system(size: 7))
            Text(text)
                .font(.system(size: 8, weight: .medium))
                .lineLimit(2)
        }
        .foregroundStyle(theme.textTertiary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var stateText: String {
        if status.needsInput { return tr("等输入", "Needs Input") }
        switch status.state {
        case "working": return tr("运行中", "Working")
        case "idle": return tr("空闲", "Idle")
        default: return tr("离线", "Offline")
        }
    }

    private var stateColor: Color {
        if status.needsInput { return theme.statusWarning }
        switch status.state {
        case "working": return theme.statusHealthy
        case "idle": return theme.textTertiary
        default: return theme.textTertiary.opacity(0.6)
        }
    }
}

struct UsageBar: View {
    let percent: Double
    let theme: PanelTheme
    @State private var animated = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(theme.progressTrack)
                RoundedRectangle(cornerRadius: 3)
                    .fill(theme.progressGradient(usedPercent: percent))
                    .frame(width: animated ? geo.size.width * min(100, max(0, percent)) / 100 : 0)
            }
        }
        .frame(height: 5)
        .onAppear {
            withAnimation(.spring(response: 0.8, dampingFraction: 0.7).delay(0.2)) { animated = true }
        }
    }
}

struct StateBadge: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 8, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(color.opacity(0.15)))
    }
}

struct PillButton: View {
    let title: String
    let icon: String
    let theme: PanelTheme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 9, weight: .semibold))
                Text(title).font(.system(size: 10, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(hovering ? theme.accentForeground : theme.textSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(hovering ? AnyShapeStyle(theme.accentGradient)
                                        : AnyShapeStyle(theme.glassBackground))
            )
            .overlay(Capsule().stroke(theme.glassBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: hovering)
        .onHover { hovering = $0 }
    }
}

struct WideButton: View {
    let title: String
    let icon: String
    let theme: PanelTheme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 10, weight: .semibold))
                Text(title).font(.system(size: 11, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(hovering ? theme.accentForeground : theme.textSecondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
                Capsule().fill(hovering ? AnyShapeStyle(theme.accentGradient)
                                        : AnyShapeStyle(theme.glassBackground))
            )
            .overlay(Capsule().stroke(theme.glassBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: hovering)
        .onHover { hovering = $0 }
    }
}

private struct GlassCard: ViewModifier {
    let theme: PanelTheme

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 14).fill(theme.cardGradient))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(theme.glassBorder, lineWidth: 1))
    }
}

/// 卡片里的区块。比 `glassCard` 收一号：圆角 8、底色更淡。
///
/// 一张页面只该有一层 14pt 的卡——它是「这是一页」的边界。页内再用同样的卡片，
/// 层级就说不清了。
private struct SectionCard: ViewModifier {
    let theme: PanelTheme

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 8).fill(theme.glassBackground))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.glassBorder, lineWidth: 1))
    }
}

extension View {
    func glassCard(_ theme: PanelTheme) -> some View { modifier(GlassCard(theme: theme)) }
    func sectionCard(_ theme: PanelTheme) -> some View { modifier(SectionCard(theme: theme)) }
}
