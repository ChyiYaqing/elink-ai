import AppKit
import Combine
import SwiftUI

/// 对账单页面和分享图共用的文字与配色。
enum ReceiptStyle {
    static func title(_ range: StatsRange) -> String {
        switch range {
        case .day: return tr("每日 AI 对账单", "Daily AI Statement")
        case .week: return tr("7 日 AI 对账单", "7-Day AI Statement")
        case .month: return tr("30 日 AI 对账单", "30-Day AI Statement")
        case .year: return tr("年度 AI 对账单", "Annual AI Statement")
        }
    }

    private static func formatter(_ template: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: tr("zh_CN", "en_US"))
        f.timeZone = StatusService.aggregationCalendar.timeZone
        f.setLocalizedDateFormatFromTemplate(template)
        return f
    }

    static func periodText(_ receipt: UsageReceipt) -> String {
        switch receipt.range {
        case .day:
            return formatter("yMMMd").string(from: receipt.issuedAt)
        case .week, .month:
            let f = formatter("MMMd")
            return "\(f.string(from: receipt.start)) – \(f.string(from: receipt.issuedAt))"
        case .year:
            let f = formatter("yMMM")
            return "\(f.string(from: receipt.start)) – \(f.string(from: receipt.issuedAt))"
        }
    }

    static func stamp(_ date: Date, _ format: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        f.timeZone = StatusService.aggregationCalendar.timeZone
        return f.string(from: date)
    }

    static func color(_ provider: String, dark: Bool) -> Color {
        switch provider {
        case "codex": return PanelTheme.codexColor(dark: dark)
        case "gemini": return PanelTheme.geminiColor(dark: dark)
        default: return PanelTheme.claudeColor(dark: dark)
        }
    }

    static func money(_ cost: Double?, cents: Bool? = true) -> String {
        cost.map { "US" + UsageFormat.money($0, cents: cents) } ?? tr("未计入", "Not counted")
    }

    static var disclaimer: String {
        tr("按官方 API 价格估算，不是实际扣款", "Estimated at API list prices, not an actual charge")
    }

    static func cacheHit(_ receipt: UsageReceipt) -> String {
        receipt.cacheHitRate.map { "\(Int(($0 * 100).rounded()))%" } ?? "—"
    }
}

/// 各客户端的费用占比
private struct ReceiptShareBar: View {
    let receipt: UsageReceipt
    let theme: PanelTheme

    var body: some View {
        let clients = receipt.clients.filter { (receipt.costShare($0) ?? 0) > 0 }
        GeometryReader { geo in
            let usable = geo.size.width - 3 * CGFloat(max(0, clients.count - 1))
            HStack(spacing: 3) {
                ForEach(clients, id: \.provider) { client in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(ReceiptStyle.color(client.provider, dark: theme.dark))
                        .frame(width: max(0, usable * (receipt.costShare(client) ?? 0)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// 分享图：一张主题色票券。固定用浅色，发给别人看时不受自己的深色模式影响。
struct ReceiptTicket: View {
    let receipt: UsageReceipt
    var mascots: PixelPetSelection = PixelPetSelection()
    var sessionsLocalOnly = false

    static let width: CGFloat = 420
    static let margin: CGFloat = 28
    private var theme: PanelTheme { PanelTheme(.light) }

    var body: some View {
        VStack(spacing: 0) {
            header
            if receipt.peak != nil {
                section { trend }
                perforation
            }
            section { clients }
            perforation
            section { totals }
        }
        .foregroundStyle(theme.textPrimary)
        .frame(width: Self.width)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        // 先合成一整张再投影，否则纸面上的字和柱子各自带阴影
        .compositingGroup()
        .shadow(color: .black.opacity(0.14), radius: 12, y: 5)
        .padding(Self.margin)
        .background(theme.backgroundGradient)
        .environment(\.colorScheme, .light)
    }

    private func section<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content().padding(.horizontal, 24).padding(.vertical, 14)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                if let logo = AppLogo.image {
                    Image(nsImage: logo).resizable().frame(width: 20, height: 20)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }
                Text(ReceiptStyle.title(receipt.range)).font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(ReceiptStyle.periodText(receipt)).font(.system(size: 12, weight: .medium)).opacity(0.85)
            }
            Text(ReceiptStyle.money(receipt.totalCost, cents: nil))
                .font(.system(size: 50, weight: .bold, design: .rounded))
                .monospacedDigit()
                .padding(.top, 8)
            Text(ReceiptStyle.disclaimer).font(.system(size: 11)).opacity(0.85)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .foregroundStyle(theme.accentForeground)
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .background(theme.accentGradient)
    }

    private var trend: some View {
        let peak = receipt.peak?.total ?? 0
        let count = receipt.trend.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tr("用量走势", "Usage over time")).font(.system(size: 12, weight: .semibold))
                Spacer()
                if receipt.trendCoverage < 0.995 {
                    // 缺了一部分时最高的那根不一定真是最高，只说覆盖了多少
                    let percent = UsageReceipt.percent(receipt.trend.reduce(0) { $0 + $1.total }, of: receipt.totalTokens)
                    Text(tr("只含 \(percent) 的用量", "Covers \(percent) of usage"))
                        .font(.system(size: 11)).foregroundStyle(theme.textSecondary)
                } else if let bar = receipt.peak {
                    Text(tr("最高 \(bar.label) · \(UsageFormat.tokens(bar.total))",
                            "Peak \(receipt.range == .day ? bar.label + ":00" : bar.label) · \(UsageFormat.tokens(bar.total))"))
                        .font(.system(size: 11)).foregroundStyle(theme.textSecondary)
                }
            }
            HStack(alignment: .bottom, spacing: count > 12 ? 3 : 8) {
                ForEach(receipt.trend.indices, id: \.self) { index in
                    let bar = receipt.trend[index]
                    VStack(spacing: 0) {
                        if bar.total == 0 {
                            theme.progressTrack.frame(height: 2)
                        }
                        ForEach(receipt.clients.reversed(), id: \.provider) { client in
                            ReceiptStyle.color(client.provider, dark: false)
                                .frame(height: 56 * CGFloat(bar.tokens[client.provider] ?? 0) / CGFloat(max(1, peak)))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 2))
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 56, alignment: .bottom)
            HStack {
                Text(receipt.trend.first?.label ?? "")
                Spacer()
                Text(receipt.trend.last?.label ?? "")
            }
            .font(.system(size: 10)).foregroundStyle(theme.textTertiary)
        }
    }

    private var clients: some View {
        VStack(spacing: 14) {
            if receipt.totalCost > 0 {
                ReceiptShareBar(receipt: receipt, theme: theme).frame(height: 8)
            }
            if receipt.clients.isEmpty {
                Text(tr("本期没有用量", "No usage in this period"))
                    .font(.system(size: 12)).foregroundStyle(theme.textSecondary)
            }
            ForEach(receipt.clients, id: \.provider) { client in
                VStack(spacing: 5) {
                    HStack(spacing: 8) {
                        PixelPetView(art: mascots.art(forProviderKey: client.provider),
                                     color: ReceiptStyle.color(client.provider, dark: false))
                            .frame(width: 20, height: 15)
                        Text(client.name)
                        if let share = receipt.costShare(client) {
                            Text("\(Int((share * 100).rounded()))%")
                                .font(.system(size: 11)).foregroundStyle(theme.textTertiary)
                        }
                        Spacer()
                        Text(ReceiptStyle.money(client.priced ? client.cost : nil))
                    }
                    .font(.system(size: 13, weight: .semibold))
                    ForEach(client.lines, id: \.model) { line in
                        HStack(spacing: 8) {
                            Text(line.model + (line.estimated ? " *" : ""))
                                .lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(UsageFormat.tokens(line.tokens)).foregroundStyle(theme.textTertiary)
                                .frame(width: 56, alignment: .trailing)
                            Text(ReceiptStyle.money(line.cost)).lineLimit(1).minimumScaleFactor(0.6).frame(width: 76, alignment: .trailing)
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textSecondary)
                        .padding(.leading, 28)
                    }
                }
            }
        }
        .monospacedDigit()
    }

    private var totals: some View {
        VStack(alignment: .leading, spacing: 14) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 12) {
                GridRow {
                    figure(tr("总 Token", "Total tokens"), UsageFormat.tokens(receipt.totalTokens))
                    figure(tr("输入", "Input"), UsageFormat.tokens(receipt.input))
                    figure(tr("输出", "Output"), UsageFormat.tokens(receipt.output))
                }
                GridRow {
                    figure(tr("缓存命中", "Cache hits"), ReceiptStyle.cacheHit(receipt))
                    figure(tr("缓存省下", "Cache savings"), receipt.cacheSaved.map { ReceiptStyle.money($0, cents: nil) } ?? "—")
                    figure(sessionsLocalOnly ? tr("本机会话", "Sessions here") : tr("会话", "Sessions"),
                           receipt.sessions.map(String.init) ?? "—")
                }
            }
            if let top = receipt.topModel {
                HStack(spacing: 6) {
                    Text(tr("用得最多", "Most used")).foregroundStyle(theme.textSecondary)
                    Text(top.model).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(UsageReceipt.percent(top.tokens, of: receipt.totalTokens) + " tokens")
                        .foregroundStyle(theme.textSecondary)
                }
                .font(.system(size: 11))
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(theme.controlAccent.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            }
            if !receipt.notes.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(receipt.notes, id: \.self) { Text("* " + $0).fixedSize(horizontal: false, vertical: true) }
                }
                .font(.system(size: 10)).foregroundStyle(theme.textTertiary)
            }
            HStack {
                Text("Elink AI")
                Spacer()
                Text(tr("生成于 ", "Generated ") + ReceiptStyle.stamp(receipt.issuedAt, "yyyy-MM-dd HH:mm"))
            }
            .font(.system(size: 10)).foregroundStyle(theme.textTertiary)
        }
        .monospacedDigit()
    }

    private func figure(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 11)).foregroundStyle(theme.textSecondary)
            Text(value).font(.system(size: 17, weight: .semibold, design: .rounded))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 票券的齿孔：两侧半圆缺口露出底色，中间一条虚线
    private var perforation: some View {
        HStack(spacing: 8) {
            notch.offset(x: -8)
            Path { p in
                p.move(to: CGPoint(x: 0, y: 8))
                p.addLine(to: CGPoint(x: Self.width - 48, y: 8))
            }
            .stroke(theme.glassBorder, style: StrokeStyle(lineWidth: 1.5, dash: [2, 4]))
            notch.offset(x: 8)
        }
        .frame(width: Self.width, height: 16)
    }

    private var notch: some View {
        Circle().fill(theme.backgroundGradient).frame(width: 16, height: 16)
    }
}

/// 对账单页面的明细卡片。
struct ReceiptStatement: View {
    let receipt: UsageReceipt
    let theme: PanelTheme
    /// 开了集群时费用与 token 是全集群的，会话数却只能数本机的 transcript
    var sessionsLocalOnly = false
    var mascots: PixelPetSelection = PixelPetSelection()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .bottom, spacing: 24) {
                    amount
                    Spacer(minLength: 0)
                    figures
                }
                VStack(alignment: .leading, spacing: 16) {
                    amount
                    figures
                }
            }
            if receipt.totalCost > 0 {
                ReceiptShareBar(receipt: receipt, theme: theme).frame(height: 12)
            }
            if receipt.clients.isEmpty {
                Text(tr("本期没有用量", "No usage in this period"))
                    .font(.system(size: 12)).foregroundStyle(theme.textSecondary)
            }
            ForEach(receipt.clients, id: \.provider) { client in
                PanelDivider(theme: theme)
                clientRows(client)
            }
            if !receipt.notes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(receipt.notes, id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) }
                }
                .font(.system(size: 11))
                .foregroundStyle(theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(theme.textPrimary.opacity(theme.dark ? 0.06 : 0.04), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .monospacedDigit()
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    private var amount: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(ReceiptStyle.periodText(receipt)).font(.system(size: 12)).foregroundStyle(theme.textSecondary)
            Text(ReceiptStyle.money(receipt.totalCost, cents: nil))
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(theme.textPrimary)
            Text(ReceiptStyle.disclaimer).font(.system(size: 11)).foregroundStyle(theme.textTertiary)
        }
        .fixedSize()
    }

    private var figures: some View {
        HStack(alignment: .top, spacing: 24) {
            figure(tr("总 Token", "Total tokens"), UsageFormat.tokens(receipt.totalTokens))
            figure(tr("输出", "Output"), UsageFormat.tokens(receipt.output))
            figure(tr("缓存命中", "Cache hits"), ReceiptStyle.cacheHit(receipt))
            figure(tr("缓存省下", "Cache savings"), receipt.cacheSaved.map { ReceiptStyle.money($0, cents: nil) } ?? "—")
            figure(sessionsLocalOnly ? tr("本机会话", "Sessions here") : tr("会话", "Sessions"),
                   receipt.sessions.map(String.init) ?? "—")
        }
        .fixedSize()
    }

    private func figure(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 11)).foregroundStyle(theme.textSecondary)
            Text(value).font(.system(size: 16, weight: .semibold)).foregroundStyle(theme.textPrimary)
        }
        .accessibilityElement(children: .combine)
    }

    private func clientRows(_ client: UsageReceipt.Client) -> some View {
        let color = ReceiptStyle.color(client.provider, dark: theme.dark)
        let largest = receipt.clients.flatMap(\.lines).compactMap(\.cost).max() ?? 0
        return VStack(spacing: 7) {
            row(tokens: client.tokens, cost: client.priced ? client.cost : nil) {
                PixelPetView(art: mascots.art(forProviderKey: client.provider), color: color)
                    .frame(width: 20, height: 15)
                Text(client.name)
            } bar: {
                Color.clear
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(theme.textPrimary)
            ForEach(client.lines, id: \.model) { line in
                row(tokens: line.tokens, cost: line.cost) {
                    Text(line.model).lineLimit(1).truncationMode(.middle).help(line.model).padding(.leading, 28)
                    if line.estimated {
                        StateBadge(text: tr("估算", "Estimated"), color: theme.textSecondary)
                            .help(UsageReceipt.estimateNote(line.model))
                    }
                } bar: {
                    GeometryReader { geo in
                        Capsule().fill(theme.progressTrack)
                        if let cost = line.cost, cost > 0, largest.isFinite {
                            Capsule().fill(color).frame(width: max(5, geo.size.width * (cost / largest)))
                        }
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(theme.textSecondary)
            }
        }
    }

    private func row<Name: View, Bar: View>(tokens: Int, cost: Double?, @ViewBuilder name: () -> Name,
                                            @ViewBuilder bar: () -> Bar) -> some View {
        HStack(spacing: 8) {
            name()
            Spacer(minLength: 8)
            bar().frame(width: 96, height: 5).accessibilityHidden(true)
            Text(UsageFormat.tokens(tokens)).frame(width: 64, alignment: .trailing)
            Text(ReceiptStyle.money(cost)).lineLimit(1).minimumScaleFactor(0.6).frame(width: 92, alignment: .trailing)
        }
        .frame(height: 18)
        .accessibilityElement(children: .combine)
    }
}

struct ReceiptView: View {
    let theme: PanelTheme
    let clusterEnabled: Bool
    var store: UsageStore = .shared
    var language: AppLanguage = AppLanguage.current
    var sessionCounter: ((Date, Date) -> Int)? = nil

    @AppStorage(MascotProvider.claude.defaultsKey) private var claudeMascot = PixelPet.defaultOption(for: .claude).id
    @AppStorage(MascotProvider.codex.defaultsKey) private var codexMascot = PixelPet.defaultOption(for: .codex).id
    @AppStorage(MascotProvider.gemini.defaultsKey) private var geminiMascot = PixelPet.defaultOption(for: .gemini).id
    @AppStorage(AppTheme.defaultsKey) private var palette = ""
    @State private var range: StatsRange = .day
    @State private var receipt: UsageReceipt?
    @State private var loadGeneration: UInt64 = 0
    /// 每渲染一次换一个：同一分钟里多次保存或从多个窗口导出都不会互相覆盖
    @State private var exportSeed = UInt64.random(in: 1...UInt64.max)
    @State private var shareImage: NSImage?
    @State private var sharePNG: Data?
    @State private var savedURL: URL?
    @State private var exportFailed = false
    @State private var copied = false

    private var mascots: PixelPetSelection {
        PixelPetSelection(claude: claudeMascot, codex: codexMascot, gemini: geminiMascot)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            toolbar
            if let receipt {
                ScrollView {
                    ReceiptStatement(receipt: receipt, theme: theme, sessionsLocalOnly: clusterEnabled, mascots: mascots)
                }
            } else {
                Text(tr("正在读取用量数据…", "Loading usage data…"))
                    .font(.system(size: 12)).foregroundStyle(theme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { load() }
        .onDisappear { loadGeneration &+= 1 }
        .onReceive(
            NotificationCenter.default
                .publisher(for: UsageStore.dataDidChangeNotification)
                .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
        ) { _ in load() }
        .onChange(of: clusterEnabled) { _ in load() }
        .onChange(of: language) { _ in
            // 旧语言的图立刻作废，不等新数据读完
            receipt = nil
            prepareImage()
            load()
        }
        .onChange(of: palette) { _ in prepareImage() }
        .onChange(of: mascots) { _ in prepareImage() }
        .onChange(of: range) { value in
            Log.user("change receipt range to \(value.rawValue)")
            receipt = nil
            load()
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Picker(tr("时间范围", "Time range"), selection: $range) {
                ForEach(StatsRange.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .id(language)
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 200)
            Spacer(minLength: 0)
            if let receipt, !receipt.isEmpty {
                if exportFailed {
                    Label(tr("图片保存失败", "Couldn't save the image"), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11)).foregroundStyle(theme.statusWarning).lineLimit(1)
                }
                PillButton(title: copied ? tr("已复制", "Copied") : tr("复制图片", "Copy Image"),
                           icon: copied ? "checkmark" : "doc.on.doc", theme: theme) {
                    Log.user("copy usage receipt image")
                    copied = copyToPasteboard()
                }
                if let savedURL {
                    PillButton(title: tr("在访达中显示", "Show in Finder"), icon: "folder", theme: theme) {
                        NSWorkspace.shared.activateFileViewerSelecting([savedURL])
                    }
                } else {
                    PillButton(title: tr("保存图片", "Save Image"), icon: "arrow.down.to.line", theme: theme) {
                        Log.user("save usage receipt image")
                        saveImage()
                    }
                    .help(tr("保存到「下载」", "Save to Downloads"))
                }
                shareButton
            }
        }
    }

    @ViewBuilder
    private var shareButton: some View {
        if let shareImage {
            let preview = SharePreview(ReceiptStyle.title(range), image: Image(nsImage: shareImage))
            // 有文件就分享文件：隔空投送、邮件附件都要文件，拿到的也是原分辨率
            if let savedURL {
                ShareLink(item: savedURL, preview: preview) { shareLabel }.buttonStyle(WorkspaceButtonStyle())
            } else {
                ShareLink(item: Image(nsImage: shareImage), preview: preview) { shareLabel }
                    .buttonStyle(WorkspaceButtonStyle())
            }
        }
    }

    private var shareLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: "square.and.arrow.up")
            Text(tr("分享…", "Share…"))
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(theme.accentForeground)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(theme.accentGradient, in: RoundedRectangle(cornerRadius: 7))
    }

    // MARK: 导出

    /// 数据一到就先渲染好：分享按钮要现成的图片
    private func prepareImage() {
        exportSeed = UInt64.random(in: 1...UInt64.max)
        shareImage = nil
        sharePNG = nil
        savedURL = nil
        exportFailed = false
        copied = false
        guard let receipt, !receipt.isEmpty else { return }
        let renderer = ImageRenderer(content: ReceiptTicket(receipt: receipt, mascots: mascots,
                                                            sessionsLocalOnly: clusterEnabled))
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        else { return }
        shareImage = image
        sharePNG = png
    }

    func exportURL(for receipt: UsageReceipt, seed: UInt64) -> URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let resolved = language == .auto ? AppLanguage.systemDefault : language
        let stamp = ReceiptStyle.stamp(receipt.issuedAt, "yyyyMMdd-HHmm")
        return downloads.appendingPathComponent(
            "elink-ai-receipt-\(stamp)-\(receipt.range.rawValue)-\(String(seed, radix: 16))-\(resolved.rawValue).png")
    }

    private func saveImage() {
        guard let receipt, let png = sharePNG else {
            exportFailed = true
            return
        }
        let url = exportURL(for: receipt, seed: exportSeed)
        do {
            try png.write(to: url, options: .atomic)
            savedURL = url
            exportFailed = false
        } catch {
            Log.warning("save receipt image failed: \(error.localizedDescription)", category: "receipt")
            exportFailed = true
        }
    }

    private func copyToPasteboard() -> Bool {
        guard let png = sharePNG, let tiff = shareImage?.tiffRepresentation else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.declareTypes([.png, .tiff], owner: nil)
        pasteboard.setData(png, forType: .png)
        pasteboard.setData(tiff, forType: .tiff)
        return true
    }

    private func load() {
        loadGeneration &+= 1
        let generation = loadGeneration
        let range = range
        let store = store
        let now = Date()
        let start = UsageReceipt.windowStart(range: range, now: now)
        let since = StatusService.dayKey(start)
        let sessionCounter = sessionCounter
        let home = FileManager.default.homeDirectoryForCurrentUser
        DispatchQueue.global(qos: .userInitiated).async {
            var usage: [String: [DailyModelUsage]] = [:]
            var categories: [String: [ModelCategoryUsage]] = [:]
            var hourly: [String: [HourlyModelUsage]] = [:]
            for (key, _) in UsageReceipt.providers {
                usage[key] = store.usage(provider: key, since: since)
                categories[key] = store.modelCategoryUsage(provider: key, since: since)
                if range == .day { hourly[key] = store.hourlyUsage(provider: key, day: since) }
            }
            let sessions = sessionCounter?(start, now) ?? UsageReceipt.sessionCount(
                since: start,
                claudeRoot: home.appendingPathComponent(".claude/projects"),
                codexRoot: home.appendingPathComponent(".codex/sessions"))
            let result = UsageReceipt.make(range: range, now: now, usage: usage,
                                           modelCategories: categories, hourly: hourly, sessions: sessions)
            DispatchQueue.main.async {
                guard generation == loadGeneration else { return }
                receipt = result
                prepareImage()
            }
        }
    }
}
