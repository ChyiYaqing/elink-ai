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
    @Published var grok = AgentStatus()
    @Published var localAccounts = UsageFetcher.LocalAccounts()
    @Published var claudeCost: CostSummary?
    @Published var codexCost: CostSummary?
    @Published var geminiCost: CostSummary?
    @Published var grokCost: CostSummary?
    @Published var updatedText = tr("用量更新中…", "Updating usage…")
    @Published var previewImage: NSImage?
    @Published var deviceSummary = tr("正在连接设备…", "Connecting to device…")
    @Published var deviceReportedError: String?
    @Published var deviceBadge = tr("连接中", "Connecting")
    @Published var deviceHealthy = false
    @Published var mode = "dashboard"
    /// 屏幕此刻停在设备监控页（空闲填充页）上，而不是用量面板。
    @Published var showsMonitor = false
    @Published var refreshingUsage = false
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
    @Published var agentSessions: [AgentSession] = []
    @Published var agentSessionsEnabled = true
    @Published var claudeCredentialState: ClaudeCredentialState = .automatic
    @Published var claudeCredentialValidating = false
    @Published var language: AppLanguage = AppLanguage.current
    @Published var theme: AppTheme = AppTheme.current
    @Published var mascots = PixelPetSelection()
    @Published var panelMaxHeight: CGFloat = 700
    @Published var globalHotKeyDisplay: String?

    var onPopOut: ((WorkspaceDestination?) -> Void)?
    var onQuitApp: (() -> Void)?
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
    var onSaveClaudeToken: ((String, @escaping (Bool) -> Void) -> Void)?
    var onRemoveClaudeToken: (() -> Bool)?

    var showGeminiCard: Bool { Self.hasData(gemini) }
    var showGrokCard: Bool {
        Self.hasData(grok) || !grok.scopedLimits.isEmpty || grokCost?.isEmpty == false
    }

    private static func hasData(_ status: AgentStatus) -> Bool {
        status.accounts?.isEmpty == false
            || status.state != "offline"
            || status.primary.percent != nil
            || status.weekly.percent != nil
            || status.tokensToday > 0
            || status.error != nil
    }

    var canRemoveClaudeCredential: Bool {
        claudeCredentialState == .configured || claudeCredentialState == .invalid
    }
}

enum UsagePanelView {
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

    /// 名册缺席的两种原因要分开说：没配地址是「去填一个」，连不上是「只能等，先看旧的」。
    /// 合成一句「lighthouse 不可达」会把从没发出过请求的情形说成网络故障。
    static func meshRosterNotice(configured: Bool, reachable: Bool, hasRoster: Bool) -> String? {
        guard configured else {
            return tr("未配置 lighthouse 地址，取不到设备清单",
                      "No lighthouse address: no roster to show")
        }
        guard !reachable else { return nil }
        return hasRoster
            ? tr("lighthouse 不可达，显示的是上一次的名册", "Lighthouse unreachable: showing the last known roster")
            : tr("lighthouse 不可达，还没有取到名册", "Lighthouse unreachable: no roster received yet")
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
}

struct CircleIconButton: View {
    let icon: String
    let theme: PanelTheme
    var size: CGFloat = 28
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(hovering ? theme.textPrimary : theme.textSecondary)
                .frame(width: size, height: size)
                .background(hovering ? theme.controlHoverFill : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceButtonStyle())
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
        let headingSuffix: String?
        let identityCaption: String?
        let fullName: String
        /// Emails and device names already appear in the heading. Repeating
        /// them on every row leaves too little room for the window title.
        let tagsWindows: Bool

        init(_ account: QuotaAccount?, among accounts: [QuotaAccount] = []) {
            guard let account else {
                visibleName = tr("账号未标识", "Account unknown")
                heading = visibleName
                headingSuffix = nil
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
            // Publish the product even from a single-source Mac so peers can
            // distinguish mixed pools, but keep the original single-row heading.
            heading = accounts.count == 1 && account.email == nil && account.geminiProduct != nil
                ? QuotaIdentity.automaticLabel(account.id) : account.displayName
            let peers = accounts.filter { $0.displayName == account.displayName }
            if peers.count > 1 {
                let suffix = account.id.suffix(6).uppercased()
                let collision = peers.contains { $0.id != account.id && $0.id.suffix(6).uppercased() == suffix }
                headingSuffix = collision ? account.id : suffix
            } else {
                headingSuffix = nil
            }
            tagsWindows = account.email == nil && account.unidentified != true
            if account.unidentified == true {
                identityCaption = tr("账号未识别", "Account unknown")
            } else {
                // Antigravity is the default Gemini source; only Gemini CLI needs a caption.
                identityCaption = accounts.count > 1 && account.email != nil && account.geminiProduct != "Antigravity"
                    ? account.geminiProduct : nil
            }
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

struct LiveProviderStatus: View {
    let status: AgentStatus
    let theme: PanelTheme

    var body: some View {
        if status.needsInput || status.state == "working" {
            let text = status.needsInput ? tr("等输入", "Needs Input") : tr("运行中", "Working")
            let dot = Circle().fill(status.needsInput ? theme.statusWarning : theme.statusHealthy).frame(width: 5, height: 5)
            // 窄卡片放不下文字时换成图标，不截成「Wo…」；两种状态靠形状区分，
            // 颜色用次要文字色：状态色在浅色紫夜下达不到图标需要的 3:1。
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    dot
                    Text(text)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }
                Image(systemName: status.needsInput ? "exclamationmark.circle.fill" : "play.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textSecondary)
            }
            .help(text)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
        }
    }
}

struct ProviderCard: View {
    let name: String
    let pet: [String]
    let accent: Color
    let status: AgentStatus
    let theme: PanelTheme
    var localAccount: (caption: String, email: String)?
    var localAccountProduct: String? = nil
    var cost: CostSummary?
    // Code Assist may report a daily quota while Antigravity reports a 5h pool.
    var primaryIsFiveHour = true
    /// Grok 只有周额度，用它当主数字。
    var weeklyOnly = false
    /// nil 表示没有可打开的统计页，卡片不可点。
    let onOpenStats: (() -> Void)?
    @State private var hovering = false

    var showsLocalAccountHeading: Bool {
        guard let localAccount else { return false }
        return status.accounts?.contains { account in
            account.email == localAccount.email
                && (localAccountProduct == nil || account.geminiProduct == localAccountProduct)
        } != true
    }

    var anonymousQuotaHeading: String? {
        guard localAccount != nil, status.quota.hasWindows || status.error != nil else { return nil }
        return tr("额度归属未确认", "Quota owner unknown")
    }

    func primaryIsFiveHour(for account: QuotaAccount?) -> Bool {
        if primaryIsFiveHour { return true }
        if let explicit = account?.usage.primaryIsFiveHour ?? (account == nil ? status.quota.primaryIsFiveHour : nil) {
            return explicit
        }
        if account?.geminiProduct == "Antigravity" { return true }
        if account != nil { return false }
        if let reset = status.primary.resetMinutes, reset > 300 { return false }
        return true
    }

    var body: some View {
        Button { onOpenStats?() } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    PixelPetView(art: pet, color: accent).frame(width: 24, height: 17)
                    Text(name).font(.system(size: 15, weight: .semibold)).fixedSize()
                    if status.accounts?.isEmpty != false, let plan = status.quota.plan {
                        planBadge(plan)
                    }
                    Spacer(minLength: 0)
                    LiveProviderStatus(status: status, theme: theme)
                    if onOpenStats != nil {
                        Image(systemName: "chevron.right").foregroundStyle(theme.textTertiary)
                    }
                }
                if let localAccount, showsLocalAccountHeading {
                    accountHeading(localAccount.email, caption: localAccount.caption)
                }
                if let accounts = status.accounts, !accounts.isEmpty {
                    ForEach(accounts) { account in
                        let owner = UsagePresentation.QuotaOwner(account, among: accounts)
                        if account.id != accounts.first?.id { PanelDivider(theme: theme) }
                        HStack(spacing: 4) {
                            accountHeading(owner.heading, caption: account.unidentified == true && localAccount != nil
                                           ? tr("额度归属未确认", "Quota owner unknown") : owner.identityCaption)
                            if let suffix = owner.headingSuffix {
                                Text(suffix)
                                    .foregroundStyle(theme.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            if let plan = account.plan ?? account.usage.plan {
                                planBadge(plan)
                            }
                        }
                        .help(owner.fullName)
                        quotaSection(account.status, owner: owner, isPrimaryAccount: account.id == accounts.first?.id,
                                     fiveHourPrimary: primaryIsFiveHour(for: account))
                    }
                } else {
                    if let anonymousQuotaHeading {
                        PanelDivider(theme: theme)
                        accountHeading(anonymousQuotaHeading, caption: nil)
                    }
                    quotaSection(status, owner: .init(nil), fiveHourPrimary: primaryIsFiveHour(for: nil))
                }
                if let cost, !cost.isEmpty {
                    costSection(cost)
                } else if status.tokensToday > 0 {
                    Text(tr("今日 \(UsageFormat.tokens(status.tokensToday)) tokens", "Today \(UsageFormat.tokens(status.tokensToday)) tokens"))
                        .foregroundStyle(theme.textSecondary)
                }
                if status.tokensToday > 0 {
                    ForEach(status.modelUsageToday, id: \.model) { usage in
                        HStack {
                            Text(usage.model).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            // 成本区的 tokens 可能含其他设备，和本机用量不是一个数；只有上面写的就是本机总量时才省略。
                            if status.modelUsageToday.count > 1 || cost?.isEmpty == false {
                                Text(UsageFormat.tokens(usage.tokens))
                            }
                        }
                        .foregroundStyle(theme.textTertiary)
                    }
                }
            }
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(theme.textPrimary)
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(hovering && onOpenStats != nil ? theme.controlHoverFill : .clear, in: RoundedRectangle(cornerRadius: 10))
            .glassCard(theme)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private func accountHeading(_ title: String, caption: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title).fontWeight(.medium).foregroundStyle(theme.textSecondary)
                .lineLimit(1).truncationMode(.middle)
            if let caption { Text(caption).foregroundStyle(theme.textTertiary) }
        }
        .help(title)
    }

    private func planBadge(_ plan: String) -> some View {
        Text(verbatim: plan)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(accent)
            .padding(.horizontal, 4)
            .padding(.vertical, 1.5)
            .background(accent.opacity(theme.dark ? 0.16 : 0.12), in: Capsule())
            .fixedSize()
    }

    @ViewBuilder
    private func quotaSection(_ status: AgentStatus, owner: UsagePresentation.QuotaOwner,
                              isPrimaryAccount: Bool = true, fiveHourPrimary: Bool? = nil) -> some View {
        let isFiveHour = fiveHourPrimary ?? primaryIsFiveHour
        let primaryLabel = isFiveHour ? tr("5 小时", "5h") : tr("主额度", "Primary")
        if weeklyOnly, let percent = status.weekly.percent {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("\(Int(percent))").font(.system(size: 32, weight: .semibold)).contentTransition(.numericText())
                Text("%").font(.system(size: 15)).foregroundStyle(theme.textSecondary)
                Spacer(minLength: 3)
                quotaTitle(tr("7 天", "7d"), owner: owner, primary: true)
            }
            UsageBar(percent: percent, theme: theme)
            primaryFootnote(UsagePresentation.quotaResetText(status.weekly.resetMinutes), status)
        } else if status.primary.percent != nil || (isPrimaryAccount && status.weekly.percent != nil) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(status.primary.percent.map { String(Int($0)) } ?? "—")
                    .font(.system(size: 32, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                if status.primary.percent != nil {
                    Text("%").font(.system(size: 15)).foregroundStyle(theme.textSecondary)
                }
                Spacer(minLength: 3)
                quotaTitle(primaryLabel, owner: owner, primary: true)
            }
            // 保持并排卡片的周额度基线一致。
            UsageBar(percent: status.primary.percent ?? 0, theme: theme)
                .opacity(status.primary.percent == nil ? 0 : 1)
            primaryFootnote(status.primary.percent == nil
                            ? UsagePresentation.missingPrimaryText(status, primaryIsFiveHour: isFiveHour)
                            : UsagePresentation.quotaResetText(status.primary.resetMinutes), status)
        } else if !status.quota.hasWindows || (status.weekly.percent == nil && status.error != nil) {
            let message = UsagePresentation.missingPrimaryText(status, primaryIsFiveHour: isFiveHour)
            Text(message).foregroundStyle(status.error == nil ? theme.textTertiary : theme.statusWarning)
                .lineLimit(2).help(message)
            if let freshness = UsagePresentation.freshnessText(status) { footnote(freshness) }
        }
        if !weeklyOnly { secondaryWindow(tr("7 天", "7d"), status.weekly, owner: owner) }
        // 主指标那一行没有出现时（账号只剩周额度或专属额度），数据年龄单独写一行。
        if status.primary.percent == nil, status.quota.hasWindows, let freshness = UsagePresentation.freshnessText(status),
           status.weekly.percent == nil ? status.error == nil : !weeklyOnly && !isPrimaryAccount {
            footnote(freshness)
        }
        ForEach(status.scopedLimits, id: \.id) { limit in
            secondaryWindow(limit.title, limit.window, owner: owner)
        }
        if status.extraUsage != nil || status.creditBalance != nil {
            extraUsageSection(status.extraUsage, balance: status.creditBalance, owner: owner)
        }
        if let notice = UsagePresentation.notice(status) {
            Text(notice.text).foregroundStyle(theme.statusWarning).lineLimit(2)
                .help(status.error ?? notice.text)
        }
    }

    /// 主指标下面一行：左边是重置时间，右边是数据年龄。放不下时分成两行。
    private func primaryFootnote(_ text: String, _ status: AgentStatus) -> some View {
        let freshness = UsagePresentation.freshnessText(status)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                footnote(text)
                Spacer(minLength: 0)
                if let freshness { footnote(freshness) }
            }
            VStack(alignment: .leading, spacing: 4) {
                footnote(text)
                if let freshness { footnote(freshness) }
            }
        }
    }

    @ViewBuilder
    private func secondaryWindow(_ title: String, _ window: UsageWindow, owner: UsagePresentation.QuotaOwner) -> some View {
        if let percent = window.percent {
            VStack(alignment: .leading, spacing: 4) {
                let reset = footnote(UsagePresentation.quotaResetText(window.resetMinutes))
                let value = Text("\(Int(percent))%")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .fixedSize()
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        quotaTitle(title, owner: owner)
                        reset
                        Spacer(minLength: 0)
                        value
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            quotaTitle(title, owner: owner)
                            Spacer(minLength: 4)
                            value
                        }
                        reset
                    }
                }
                UsageBar(percent: percent, theme: theme)
            }
            .padding(.top, 4)
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text).monospacedDigit().foregroundStyle(theme.textTertiary).lineLimit(2).help(text)
    }

    private func quotaTitle(_ title: String, owner: UsagePresentation.QuotaOwner, primary: Bool = false) -> some View {
        Text(title)
            .font(.system(size: primary ? 11 : 12))
            .foregroundStyle(theme.textSecondary)
            .lineLimit(1)
            .help("\(title) · \(owner.fullName)")
            .accessibilityLabel(Text("\(title) · \(owner.fullName)"))
    }

    /// 额外用量：订阅额度之外按量计费的池子，以及账号上还剩多少积分。
    /// 数已经换算好、单位也跟着数走，这里只负责显示。
    ///
    /// 两者可以各自单独出现：有的账号只有积分余额没有月度上限，反过来也有。
    private func extraUsageSection(_ extra: ExtraUsage?, balance: Double?,
                                   owner: UsagePresentation.QuotaOwner) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            PanelDivider(theme: theme)
            if let extra {
                HStack {
                    quotaTitle(tr("额外用量", "Extra usage"), owner: owner)
                    Spacer(minLength: 3)
                    Text(tr("已用 \(Int(extra.percent))%", "\(Int(extra.percent))% used"))
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(theme.textSecondary)
                }
                UsageBar(percent: extra.percent, theme: theme)
                let pair = UsageFormat.amountPair(extra.used, extra.limit, unit: extra.unit)
                Text(tr("本月：\(pair)", "This month: \(pair)"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
            }
            if let balance {
                HStack {
                    quotaTitle(tr("积分余额", "Credit balance"), owner: owner)
                    Spacer(minLength: 3)
                    Text(UsageFormat.credits(balance))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.textTertiary)
                }
            }
        }
    }

    static func unpricedTooltip(for cost: CostSummary) -> String {
        if !cost.unpricedModels.isEmpty {
            return tr(
                "以下模型没有定价，未计入金额：\(cost.unpricedModels.joined(separator: "、"))",
                "Unpriced models excluded from cost: \(cost.unpricedModels.joined(separator: ", "))"
            )
        }
        return tr("有模型没有定价，未计入金额", "Some models have no pricing and are not counted")
    }

    /// 成本。是「同样的量走官方 API 要花多少」的折算，不是账单——订阅额度内
    /// 并不按 token 收费，措辞必须守住这个口径。
    private func costSection(_ cost: CostSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            PanelDivider(theme: theme)
            HStack(spacing: 4) {
                Text(tr("成本", "Cost"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textPrimary)
                Text(tr("API 等价", "API-equivalent"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
                Spacer()
                if cost.hasUnpriced {
                    let tooltip = Self.unpricedTooltip(for: cost)
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.statusWarning)
                        .help(tooltip)
                        .accessibilityLabel(Text(tooltip))
                }
            }
            costLine(tr("今日", "Today"), cost: cost.todayCost, tokens: cost.todayTokens)
            costLine(tr("近 30 天", "Last 30 days"), cost: cost.monthCost, tokens: cost.monthTokens)
        }
    }

    private func costLine(_ label: String, cost: Double, tokens: Int) -> some View {
        HStack(spacing: 4) {
            Text("\(label):")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.textTertiary)
            Text("\(UsageStats.costText(cost)) · \(UsageFormat.tokens(tokens)) tokens")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.textSecondary)
            Spacer(minLength: 0)
        }
    }
}

struct UsageBar: View {
    let percent: Double
    let theme: PanelTheme
    var paceFraction: Double? = nil
    var showOriginDot: Bool = false
    /// 接在已用部分后面的浅色一段，0...100
    var waiting: Double = 0

    var body: some View {
        let clampedPercent = min(100, max(0, percent))
        let enhanced = showOriginDot || paceFraction != nil
        let trackHeight: CGFloat = enhanced ? 4.5 : 5
        let barHeight: CGFloat = enhanced ? 11 : 5
        GeometryReader { geo in
            let fillWidth: CGFloat = {
                guard clampedPercent > 0 else { return 0 }
                let raw = geo.size.width * clampedPercent / 100
                return showOriginDot ? min(geo.size.width, max(trackHeight, raw)) : raw
            }()
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(theme.progressTrack)
                    .frame(height: trackHeight)
                // 一直都在，宽度才能和已用部分一起变化
                Capsule()
                    .fill(theme.statusWarning.opacity(0.4))
                    .frame(width: waiting > 0 ? geo.size.width * min(100, clampedPercent + waiting) / 100 : 0,
                           height: trackHeight)
                    .animation(.easeOut(duration: 0.2), value: clampedPercent + waiting)
                if showOriginDot && clampedPercent <= 0 {
                    Circle()
                        .fill(theme.progressGradient(usedPercent: 0))
                        .frame(width: 5, height: 5)
                } else {
                    Capsule()
                        .fill(theme.progressGradient(usedPercent: percent))
                        .frame(width: fillWidth, height: trackHeight)
                        .animation(.easeOut(duration: 0.2), value: percent)
                }
                if let rawPace = paceFraction {
                    let pace = min(0.98, max(0.02, rawPace))
                    let tickWidth: CGFloat = 2.5
                    let x = max(0, min(geo.size.width - tickWidth, geo.size.width * pace - tickWidth / 2))
                    Capsule()
                        .fill(theme.progressGradient(usedPercent: percent))
                        .overlay(Capsule().strokeBorder(theme.glassBackground.opacity(0.5), lineWidth: 0.5))
                        .frame(width: tickWidth, height: 11)
                        .offset(x: x)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: barHeight)
    }
}

/// 状态色只做底色，文字用正文色：状态色直接写字时，多个主题下都达不到 4.5:1。
struct StateBadge: View {
    static let tint = 0.18
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(color.opacity(Self.tint), in: Capsule())
    }
}

struct PillButton: View {
    let title: String
    let icon: String
    let theme: PanelTheme
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(title)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .controlSurface(theme)
        }
        .buttonStyle(WorkspaceButtonStyle())
    }
}

struct PanelDivider: View {
    let theme: PanelTheme
    @Environment(\.pixelLength) private var pixel

    var body: some View {
        Rectangle().fill(theme.glassBorder).frame(height: pixel)
    }
}

private struct BorderedSurface<Fill: ShapeStyle>: ViewModifier {
    let theme: PanelTheme
    let radius: CGFloat
    let fill: Fill
    @Environment(\.pixelLength) private var pixel

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        content.background(fill, in: shape)
            .overlay(shape.strokeBorder(theme.glassBorder, lineWidth: pixel).allowsHitTesting(false))
    }
}

private struct ControlSurface: ViewModifier {
    let theme: PanelTheme
    let foreground: Color
    @State private var hovering = false

    func body(content: Content) -> some View {
        content.font(.system(size: 12, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(foreground)
            .modifier(BorderedSurface(theme: theme, radius: 7,
                                      fill: hovering ? theme.controlHoverFill : theme.glassBackground))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

private struct RowHighlight: ViewModifier {
    let theme: PanelTheme
    let selected: Bool
    let radius: CGFloat
    let fill: Color
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(selected ? fill : hovering ? theme.controlHoverFill : .clear,
                        in: RoundedRectangle(cornerRadius: radius))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

extension View {
    func glassCard(_ theme: PanelTheme) -> some View {
        modifier(BorderedSurface(theme: theme, radius: 10, fill: theme.cardGradient))
    }

    func sectionCard(_ theme: PanelTheme) -> some View {
        modifier(BorderedSurface(theme: theme, radius: 8, fill: theme.glassBackground))
    }

    /// 列表的浅灰外层，里面放 `glassCard` 的白色卡片。
    func listSurface(_ theme: PanelTheme) -> some View {
        background(theme.textPrimary.opacity(theme.dark ? 0.03 : 0.035), in: RoundedRectangle(cornerRadius: 12))
    }

    /// `listSurface` 里可点的一张卡片，选中时加强调色描边。
    func listCard(_ theme: PanelTheme, selected: Bool = false) -> some View {
        rowHighlight(theme, selected: selected, radius: 10)
            .glassCard(theme)
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(theme.controlAccent.opacity(selected ? 0.6 : 0), lineWidth: 1).allowsHitTesting(false))
    }

    func controlSurface(_ theme: PanelTheme, foreground: Color? = nil) -> some View {
        modifier(ControlSurface(theme: theme, foreground: foreground ?? theme.textPrimary))
    }

    func rowHighlight(_ theme: PanelTheme, selected: Bool = false, radius: CGFloat = 7,
                      fill: Color? = nil) -> some View {
        modifier(RowHighlight(theme: theme, selected: selected, radius: radius, fill: fill ?? theme.selectionFill))
    }
}
