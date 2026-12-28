import SwiftUI

/// 历史窗口长度。
///
/// 默认一小时：五分钟一个桶，一小时是十二格，刚断的那一下在这个尺度上占满一格，一眼
/// 就能看见。更长的窗口回答的是另一个问题——「昨晚是不是断了」——需要时手动切过去。
enum MeshHistorySpan: String, CaseIterable, Identifiable {
    case hour, sixHours, day

    var id: String { rawValue }

    var seconds: TimeInterval {
        switch self {
        case .hour: return 3600
        case .sixHours: return 6 * 3600
        case .day: return 24 * 3600
        }
    }

    var label: String {
        switch self {
        case .hour: return "1h"
        case .sixHours: return "6h"
        case .day: return "24h"
        }
    }
}

final class MeshDetailModel: ObservableObject {
    @Published var span: MeshHistorySpan = .hour
    @Published var localHistory: [String: [MeshBucketPoint]] = [:]
    @Published var lighthouseHistory: [String: [MeshBucketPoint]] = [:]
    @Published var lighthouseError: MeshHistoryError?
    @Published var loading = false
    /// 时间轴的右端。取自加载那一刻并固定下来，否则每次重绘轴都在悄悄右移，
    /// 上下两张图对不齐，读出来的时刻是错的。
    @Published var anchor = Date()
    private var timer: Timer?

    var window: ClosedRange<Date> { anchor.addingTimeInterval(-span.seconds)...anchor }

    deinit { timer?.invalidate() }

    /// 页面开着就自己重载。表头的年龄和状态点跟着 MeshMonitor 走，图却只在
    /// 打开那一刻取过一次——一张在动的表头配一张冻住的图，比整页都不动更容易看错。
    ///
    /// 节拍对齐探测的 30 秒：更密只是把同一份数据再读一遍，而每次重载都要读一遍库
    /// 并向 lighthouse 要一次历史。
    func startAutoReload(mesh: MeshMonitor, interval: TimeInterval = 30) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.load(mesh: mesh)
        }
    }

    func stopAutoReload() {
        timer?.invalidate()
        timer = nil
    }

    func load(mesh: MeshMonitor) {
        guard !loading else { return }
        loading = true
        let seconds = span.seconds
        let loadedAt = Date()
        let names = mesh.hosts.map(\.name)
        // 一天 × 六台是上千行，读 SQLite 不放在主线程上，否则翻页时面板会顿一下
        DispatchQueue.global(qos: .userInitiated).async {
            var local: [String: [MeshBucketPoint]] = [:]
            for name in names { local[name] = mesh.history(for: name, window: seconds) }
            DispatchQueue.main.async {
                self.anchor = loadedAt
                self.localHistory = local
            }
        }
        mesh.fetchLighthouseHistory(window: seconds) { [weak self] result in
            guard let self else { return }
            self.loading = false
            switch result {
            case .success(let history):
                self.lighthouseHistory = history
                self.lighthouseError = nil
            case .failure(let error):
                self.lighthouseHistory = [:]
                self.lighthouseError = error
            }
        }
    }
}

/// Nebula overlay 的完整视图。
///
/// 主列表里那张卡只回答「现在几台通」；这里回答「哪条链路、什么时候断的」。和用量统计
/// 一样是面板里的一层覆盖：点卡片进来，点返回回去，不另开窗口。
struct MeshDetailView: View {
    @ObservedObject var mesh: MeshMonitor
    /// lighthouse 地址和出口 NAT 都挂在面板模型上。这一页开着时弹窗仍在轮询，
    /// 那份拷贝跟着一起更新。
    @ObservedObject var panel: PanelModel
    let theme: PanelTheme
    var layout: WorkspaceLayoutStyle = .compact
    var autoReload = true
    let onBack: () -> Void
    @StateObject private var model = MeshDetailModel()
    @State private var hovered: [String: MeshBucketPoint] = [:]
    @State private var expanded: Set<String> = []
    /// 哪几台展开了 lighthouse 视角的延迟折线。默认一台都没有。
    @State private var lighthouseOpen: Set<String> = []

    /// 一台节点 + 它在这个窗口里的结论。
    private typealias Row = (host: MeshHostView, report: MeshHostReport)

    /// 坏的排前面。名册是字典序，而字典序里出事的那台可能排在第十个——表头写着
    /// 「9 台可达」，却要滚过九个健康的区块才知道是哪一台不可达。
    private var rows: [Row] {
        let hosts = Dictionary(mesh.hosts.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let reports = mesh.hosts.map { host in
            MeshAnalysis.report(name: host.name, state: host.state,
                                local: model.localHistory[host.name] ?? [],
                                lighthouse: model.lighthouseHistory[host.name] ?? [])
        }
        return MeshAnalysis.sorted(reports).compactMap { report in
            hosts[report.name].map { (host: $0, report: report) }
        }
    }

    var body: some View {
        let rows = self.rows
        return VStack(alignment: .leading, spacing: 12) {
            header(rows)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    settings
                    legend
                    // 时间轴放在列表上方共享：每台用的都是同一个窗口，
                    // 各印一遍刻度只是把同一根轴抄十遍。
                    axis.padding(.horizontal, layout == .regular ? 16 : 8)
                    if mesh.hosts.isEmpty {
                        Text(tr("等待第一份名册…", "Waiting for the first roster…"))
                            .font(.system(size: 11))
                            .foregroundStyle(theme.textTertiary)
                            .padding(.vertical, 24)
                    }
                    ForEach(rows, id: \.host.name) { row in
                        hostBlock(row)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(layout == .regular ? 16 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { updateAutoReload() }
        .onDisappear { model.stopAutoReload() }
        .onChange(of: autoReload) { _ in updateAutoReload() }
        .onChange(of: panel.lighthouseURL) { _ in if autoReload { model.load(mesh: mesh) } }
        .onChange(of: model.span) { _ in model.load(mesh: mesh) }
    }

    private func updateAutoReload() {
        guard autoReload else {
            model.stopAutoReload()
            return
        }
        mesh.refreshIfStale()
        model.load(mesh: mesh)
        model.startAutoReload(mesh: mesh)
    }

    // MARK: - 顶部

    private var spanPicker: some View {
        Picker("", selection: $model.span) {
            ForEach(MeshHistorySpan.allCases) { span in
                Text(span.label).tag(span)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: .infinity)
    }

    private func header(_ rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if layout == .compact {
                    PillButton(title: tr("返回", "Back"), icon: "chevron.left", theme: theme,
                               action: onBack)
                    Text(tr("Nebula 网络", "Nebula Overlay"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                } else if !rows.isEmpty {
                    headline(rows)
                }
                Spacer()
                if layout == .regular { spanPicker.fixedSize() }
                PillButton(title: model.loading ? tr("加载中…", "Loading…") : tr("刷新", "Refresh"),
                           icon: "arrow.clockwise", theme: theme) {
                    Log.user("refresh nebula overlay history")
                    mesh.refreshIfStale(maxAge: 0)
                    model.load(mesh: mesh)
                }
                .disabled(model.loading)
            }
            if layout == .compact { spanPicker }
            // 这一句要在不滚动、不悬停的情况下把「什么时候有问题」答完
            if layout == .compact && !rows.isEmpty { headline(rows) }
            Text(UsagePanelView.meshSubtitle(
                total: mesh.hosts.count,
                reachable: mesh.hosts.filter { $0.state == .online }.count,
                updatedAt: mesh.updatedAt
            ))
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(theme.textTertiary)
            if !mesh.icmpAvailable {
                notice(tr("无法打开 ICMP socket，本机可达性暂时测不了",
                          "No ICMP socket: reachability unavailable on this host"))
            }
            if let text = UsagePanelView.meshRosterNotice(
                configured: mesh.configured, reachable: mesh.lighthouseReachable, hasRoster: !mesh.hosts.isEmpty) {
                notice(text)
            }
        }
    }

    private func headline(_ rows: [Row]) -> some View {
        Text(MeshAnalysis.headline(rows.map(\.report), window: model.window))
            .font(.system(size: layout == .regular ? 15 : 11, weight: .semibold))
            .foregroundStyle(rows.contains { $0.report.fault >= .recovered }
                ? theme.statusWarning : theme.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }

    var configureLighthouseButton: PillButton {
        PillButton(title: tr("配置 Lighthouse…", "Configure Lighthouse…"), icon: "gearshape.fill", theme: theme) {
            panel.onOpenSettings?(.network)
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let nat = UsagePanelView.clusterNatDetail(panel.natObservation,
                                                         unavailable: panel.natUnavailable) {
                HStack(alignment: .top, spacing: 8) {
                    Text(tr("出口 NAT", "Egress NAT"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.textTertiary)
                        .frame(width: 62, alignment: .leading)
                    Text(nat)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textSecondary)
                }
            }
            HStack(spacing: 8) {
                Text("Lighthouse")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
                    .frame(width: 62, alignment: .leading)
                let address = panel.lighthouseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                Text(address.isEmpty ? tr("未配置", "Not configured") : address)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                configureLighthouseButton
            }
            Text(tr("设备清单由跑着 elink-tui --headless 的 lighthouse 提供；留空则关闭本视图。",
                    "The roster comes from a lighthouse running elink-tui --headless; empty disables this view."))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.textTertiary)
        }
        .padding(layout == .regular ? 16 : 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sectionCard(theme)
    }

    /// 图里三种标记各是什么意思。画法与图一致——图例和图不一致比没有图例更糟。
    private var legend: some View {
        HStack(spacing: 12) {
            legendItem(tr("最快–最慢", "fastest–slowest"),
                       color: theme.seriesColor.opacity(theme.dark ? 0.38 : 0.28), height: 11)
            legendItem(tr("丢包", "some lost"), color: theme.statusWarning, height: 4)
            legendItem(tr("全部不通", "nothing through"), color: theme.statusCritical, height: 8)
            HStack(spacing: 4) {
                Rectangle().fill(.clear).frame(width: 4, height: 11)
                Text(tr("空白 = 没有探测", "blank = not probed"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
            }
            Spacer()
        }
    }

    private func legendItem(_ text: String, color: Color, height: CGFloat) -> some View {
        HStack(spacing: 4) {
            // 竖条和丢包标记都是贴着基线量的，图例也贴着底对齐
            Capsule().fill(color)
                .frame(width: 4, height: height)
                .frame(height: 11, alignment: .bottom)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.textTertiary)
        }
    }

    private func notice(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(theme.statusWarning)
    }

    // MARK: - 每台节点

    /// 一台节点。默认折叠：一张不带刻度的小图就够回答「在不在抖、丢没丢包」，
    /// 具体多少毫秒是追问。十台节点各展开两张带刻度的图是 3000pt 的滚动，
    /// 出事的那台大概率不在第一屏。
    private func hostBlock(_ row: Row) -> some View {
        let host = row.host
        let open = expanded.contains(host.name)
        let local = model.localHistory[host.name] ?? []
        let lighthouse = model.lighthouseHistory[host.name] ?? []
        let missing = Self.lighthouseNotice(
            model.lighthouseError, hasSeries: model.lighthouseHistory[host.name] != nil)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                Log.user("\(open ? "collapse" : "expand") nebula host")
                withAnimation(.easeOut(duration: 0.2)) {
                    if open { expanded.remove(host.name) } else { expanded.insert(host.name) }
                }
            } label: {
                hostHeader(row, open: open)
            }
            .buttonStyle(.plain)

            if open {
                series(key: "local:\(host.name)",
                       title: tr("本机 → \(host.name)", "this host → \(host.name)"),
                       points: local, missing: nil)
                // 紧凑模式下 lighthouse 的延迟默认不画。本机视角回答「我这里通不通、快不快」，
                // 是排查时先问的那一个；对端的延迟是追问，而它占的高度和本机那张一样，
                // 展开一台就要滚过两张图。对端断没断仍由表头那句「几点到几点不通」
                // 兜住——MeshAnalysis.report 有 lighthouse 中断时优先用它。
                if layout == .regular || lighthouseOpen.contains(host.name) {
                    series(key: "lighthouse:\(host.name)",
                           title: tr("lighthouse → \(host.name)", "lighthouse → \(host.name)"),
                           points: lighthouse, missing: missing)
                } else {
                    compactSeries(title: tr("lighthouse →", "from lighthouse"),
                                  points: lighthouse, missing: missing)
                }
                if layout == .compact && missing == nil {
                    lighthouseToggle(host.name)
                }
                axis
            } else {
                compactSeries(title: tr("本机 →", "from here"), points: local, missing: nil)
                compactSeries(title: tr("lighthouse →", "from lighthouse"),
                              points: lighthouse, missing: missing)
            }
        }
        .padding(layout == .regular ? 16 : 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sectionCard(theme)
    }

    private func hostHeader(_ row: Row, open: Bool) -> some View {
        let host = row.host
        // 440pt 宽放不下「名字 + overlay 地址 + 延迟 + 状态」一行，状态另起一行：
        // 它是四者里最长的，挤在一行会先把 overlay 地址截断
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle()
                    .fill(stateColor(host))
                    .frame(width: 6, height: 6)
                Text(host.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                Text(host.overlay)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textTertiary)
                Spacer()
                if layout == .regular {
                    StateBadge(text: UsagePanelView.meshStateText(host), color: stateColor(host)).lineLimit(1)
                }
                Text(host.latestRttUs.map { UsagePanelView.meshLatency(Int($0)) } ?? "—")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.textPrimary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.textTertiary)
                    .rotationEffect(.degrees(open ? 90 : 0))
            }
            HStack(spacing: 8) {
                if layout == .compact {
                    Text(UsagePanelView.meshStateText(host))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(stateColor(host))
                }
                // 折叠状态下这一句就是答案：不必展开、不必悬停、不必数格子
                if let when = MeshAnalysis.outageText(row.report.outages,
                                                     window: model.window) {
                    Text(when)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.statusWarning)
                }
                Spacer()
            }
            .padding(.leading, 14)
        }
        .contentShape(Rectangle())
    }

    private func stateColor(_ host: MeshHostView) -> Color {
        UsagePanelView.meshStateColor(host.state, theme: theme)
    }

    /// 折叠时的一条链路：标题 + 一张不带刻度的图。
    ///
    /// 这一格要在不展开、不悬停的情况下答完「在不在抖、丢没丢包」。具体多少毫秒是
    /// 追问，展开了才给——所以刻度标签在这里关掉，24pt 的高度也放不下它们。
    private func compactSeries(title: String, points: [MeshBucketPoint],
                               missing: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
            if let missing {
                Text(missing)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.statusWarning)
            } else {
                MeshLatencyChart(points: points, window: model.window, theme: theme,
                                 showsScale: false)
                    .frame(height: 24)
            }
        }
    }

    private func lighthouseToggle(_ name: String) -> some View {
        let open = lighthouseOpen.contains(name)
        return Button {
            Log.user("\(open ? "hide" : "show") lighthouse latency")
            withAnimation(.easeOut(duration: 0.2)) {
                if open { lighthouseOpen.remove(name) } else { lighthouseOpen.insert(name) }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chart.xyaxis.line").font(.system(size: 11, weight: .semibold))
                Text(open ? tr("收起 lighthouse 侧的延迟", "Hide latency from the lighthouse")
                          : tr("看 lighthouse 侧的延迟", "Show latency from the lighthouse"))
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(theme.textTertiary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 一条链路的完整呈现：摘要 + 带刻度的延迟图。
    ///
    /// 「通不通」不再另起一条色带：丢包和中断已经画在图的基线上，两套画法说同一件事
    /// 只会让人去比对它们哪个准。
    @ViewBuilder
    private func series(key: String, title: String, points: [MeshBucketPoint],
                        missing: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            // 标题和摘要各占一行：两者并排要 300pt 以上，440pt 的面板里摘要会被吃掉，
            // 而「三分之一探测没回来」正是这一段要说的话
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
            Text(UsagePanelView.meshHistorySummary(points: points, hovered: hovered[key]))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(theme.textTertiary)
            if let missing {
                Text(missing)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.statusWarning)
                    .frame(height: 20, alignment: .leading)
            } else {
                let chart = MeshLatencyChart(points: points, window: model.window,
                                             theme: theme) { point in
                    hovered[key] = point
                }
                chart.frame(height: chart.hasPlottableData ? (layout == .regular ? 92 : 56) : 12)
            }
        }
    }

    /// lighthouse 序列缺席时说清是哪一种缺席。
    static func lighthouseNotice(_ error: MeshHistoryError?, hasSeries: Bool) -> String? {
        switch error {
        case .notConfigured:
            return tr("未配置 lighthouse 地址，看不到对端视角",
                      "No lighthouse address: the far-side view is unavailable")
        case .unreachable:
            return tr("lighthouse 取历史失败，只能看到本机视角",
                      "Could not fetch history from the lighthouse: local view only")
        case .unsupported:
            return tr("lighthouse 版本过旧，尚不提供历史（需 elink-tui 支持 /history）",
                      "This lighthouse is too old to serve history (needs elink-tui with /history)")
        case .none:
            return hasSeries ? nil : tr("lighthouse 没有这台设备的探测记录",
                                        "The lighthouse has no probe record for this node")
        }
    }

    private var axis: some View {
        HStack(spacing: 0) {
            ForEach(Array(Self.axisLabels(window: model.window).enumerated()), id: \.offset) { item in
                Text(item.element)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textTertiary)
                    .frame(maxWidth: .infinity,
                           alignment: item.offset == 0 ? .leading
                               : (item.offset == 4 ? .trailing : .center))
            }
        }
    }

    /// 五个等距刻度。满一天的窗口带上日期。
    ///
    /// 门槛正好压在 24 小时上：一天的窗口分五段，首尾两个刻度的时刻必然相同，只写
    /// 「22:13」会在轴的两端印出同一个标签。
    static func axisLabels(window: ClosedRange<Date>, count: Int = 5,
                           locale: Locale = .current) -> [String] {
        let span = window.upperBound.timeIntervalSince(window.lowerBound)
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(span >= 24 * 3600 ? "Mdjmm" : "jmm")
        return (0..<count).map { step in
            let ratio = Double(step) / Double(max(count - 1, 1))
            return formatter.string(from: window.lowerBound.addingTimeInterval(span * ratio))
        }
    }
}
