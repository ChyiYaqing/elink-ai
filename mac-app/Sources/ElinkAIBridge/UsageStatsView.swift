import Combine
import SwiftUI

enum StatsRange: String, CaseIterable {
    case day, week, month, year

    var title: String {
        switch self {
        case .day: return tr("日", "Day")
        case .week: return tr("周", "Week")
        case .month: return tr("月", "Month")
        case .year: return tr("年", "Year")
        }
    }

    var summaryTitle: String {
        switch self {
        case .day: return tr("今日", "Today")
        case .week: return tr("近 7 天", "Last 7 days")
        case .month: return tr("近 30 天", "Last 30 days")
        case .year: return tr("近 12 个月", "Last 12 months")
        }
    }
}

struct StatsBucket: Identifiable, Equatable {
    let id: String       // 日桶 "yyyy-MM-dd"，月桶 "yyyy-MM"
    let label: String
    let models: [String: Int]
    var total: Int { models.values.reduce(0, +) }
}

/// 卡片上的成本汇总：今日与近 30 天的 API 等价成本和 token 量。
///
/// 这不是账单——日常用量走订阅，额度内并不按 token 收费。它回答的是「同样这些量
/// 走官方 API 要花多少」，`hasUnpriced` 为真时其中还有没定价的模型没算进来，
/// 显示端必须把这个缺口说出来，否则一个偏低的数字看不出偏低。
struct CostSummary: Equatable {
    var todayCost = 0.0
    var todayTokens = 0
    var monthCost = 0.0
    var monthTokens = 0
    var hasUnpriced = false
    var unpricedModels: [String] = []

    var isEmpty: Bool { monthTokens == 0 }
}

struct DeviceUsage: Identifiable, Equatable {
    let nodeID: String?          // nil = 无来源标记的本地行
    let models: [String: Int]
    var total: Int { models.values.reduce(0, +) }
    var id: String { nodeID ?? "" }
}

/// 当前窗口内的缓存效率统计：命中率 + 按官方 API 价差折算的缓存节省金额。
struct CacheEfficiency: Equatable {
    let hitRate: Double
    let cacheReadTokens: Int
    let savedCost: Double
}

/// 年视图日历热力图中的单天格子。
struct HeatmapDay: Identifiable, Equatable {
    let id: String        // "yyyy-MM-dd" 或填充占位键
    let label: String
    let tokens: Int
    let level: Int        // 0...4，0 表示无用量
    let isInRange: Bool
}

enum UsageStats {
    static func buckets(rows: [DailyModelUsage], range: StatsRange, now: Date = Date()) -> [StatsBucket] {
        let calendar = StatusService.aggregationCalendar
        var byDay: [String: [String: Int]] = [:]
        for row in rows {
            byDay[row.day, default: [:]][row.model, default: 0] += row.tokens
        }
        switch range {
        case .day:
            // 「日」档走 hourlyBuckets（小时表），不使用天粒度行
            return []
        case .week, .month:
            let count = range == .week ? 7 : 30
            return (0..<count).reversed().map { offset in
                let date = calendar.date(byAdding: .day, value: -offset, to: now) ?? now
                let key = StatusService.dayKey(date)
                let label = "\(calendar.component(.month, from: date))/\(calendar.component(.day, from: date))"
                return StatsBucket(id: key, label: label, models: byDay[key] ?? [:])
            }
        case .year:
            var byMonth: [String: [String: Int]] = [:]
            for (day, models) in byDay {
                let key = String(day.prefix(7))
                for (model, tokens) in models {
                    byMonth[key, default: [:]][model, default: 0] += tokens
                }
            }
            return (0..<12).reversed().map { offset in
                let date = calendar.date(byAdding: .month, value: -offset, to: now) ?? now
                let key = String(StatusService.dayKey(date).prefix(7))
                let month = calendar.component(.month, from: date)
                let label = tr("\(month)月",
                    ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                     "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][month - 1])
                return StatsBucket(id: key, label: label, models: byMonth[key] ?? [:])
            }
        }
    }

    /// 「日」档的设备占比走小时行：那一档的图和明细都由小时行渲染，设备占比也必须
    /// 同源，否则同一屏上会出现两个对不上的总量。
    /// bucketID 非空时只统计那一个小时，与悬停某天/某月的口径一致。
    static func deviceTotals(hourly rows: [HourlyModelUsage],
                             bucketID: String? = nil) -> [DeviceUsage] {
        var byNode: [String?: [String: Int]] = [:]
        for row in rows {
            if let bucketID, String(format: "%02d", row.hour) != bucketID { continue }
            byNode[row.nodeID, default: [:]][row.model, default: 0] += row.tokens
        }
        return byNode
            .map { DeviceUsage(nodeID: $0.key, models: $0.value) }
            .sorted {
                $0.total == $1.total
                    ? ($0.nodeID ?? "") < ($1.nodeID ?? "")
                    : $0.total > $1.total
            }
    }

    /// 范围内各设备的 token 总量与模型明细，按总量降序（并列按 nodeID 升序保证稳定）。
    /// bucketID 非空时只统计该桶（悬停某天/某月），与 detail 的口径保持一致
    static func deviceTotals(rows: [DailyModelUsage], range: StatsRange,
                             now: Date = Date(), bucketID: String? = nil) -> [DeviceUsage] {
        // 复用 buckets 的时间窗口，保证设备总和与图表总量一致
        let keys = bucketID.map { Set([$0]) }
            ?? Set(buckets(rows: [], range: range, now: now).map(\.id))
        var byNode: [String?: [String: Int]] = [:]
        for row in rows {
            let key = range == .year ? String(row.day.prefix(7)) : row.day
            guard keys.contains(key) else { continue }
            byNode[row.nodeID, default: [:]][row.model, default: 0] += row.tokens
        }
        return byNode
            .map { DeviceUsage(nodeID: $0.key, models: $0.value) }
            .sorted {
                $0.total == $1.total
                    ? ($0.nodeID ?? "") < ($1.nodeID ?? "")
                    : $0.total > $1.total
            }
    }

    /// 今日 0-23 时的小时桶，固定 24 个，id "00".."23"
    static func hourlyBuckets(rows: [HourlyModelUsage]) -> [StatsBucket] {
        var byHour: [Int: [String: Int]] = [:]
        for row in rows {
            byHour[row.hour, default: [:]][row.model, default: 0] += row.tokens
        }
        return (0..<24).map { hour in
            StatsBucket(id: String(format: "%02d", hour), label: tr("\(hour)时", "\(hour)"),
                        models: byHour[hour] ?? [:])
        }
    }

    /// 全范围内按总量降序的模型列表，决定堆叠顺序与配色
    static func modelOrder(_ buckets: [StatsBucket]) -> [String] {
        var totals: [String: Int] = [:]
        for bucket in buckets {
            for (model, tokens) in bucket.models { totals[model, default: 0] += tokens }
        }
        return totals
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map(\.key)
    }

    /// Token 分类的展示顺序与名称。
    static var categoryOrder: [(key: String, label: String)] {
        [("input", tr("输入", "Input")),
         ("output", tr("输出", "Output")),
         ("cache_read", tr("缓存读取", "Cache Read")),
         ("cache_write", tr("缓存写入", "Cache Write")),
         ("reasoning", tr("推理", "Reasoning"))]
    }

    /// 某个 day 键是否落在当前范围窗口内。
    /// 分类总量和金额必须共用这一套判断，否则面板上会出现「token 变了金额没跟着变」
    /// 这种对不上的组合——两份各自实现的窗口逻辑迟早会分叉。
    static func windowFilter(range: StatsRange, now: Date = Date()) -> (String) -> Bool {
        switch range {
        case .day:
            let today = StatusService.dayKey(now)
            return { $0 == today }
        case .week, .month, .year:
            let keys = Set(buckets(rows: [], range: range, now: now).map(\.id))
            let monthly = range == .year
            return { keys.contains(monthly ? String($0.prefix(7)) : $0) }
        }
    }

    /// 当前范围窗口内的 token 分类总量；分类数据仅本机、按天累积
    static func categoryTotals(rows: [DailyCategoryUsage], range: StatsRange,
                               now: Date = Date()) -> [String: Int] {
        let inWindow = windowFilter(range: range, now: now)
        var totals: [String: Int] = [:]
        for row in rows where inWindow(row.day) {
            totals[row.category, default: 0] += row.tokens
        }
        return totals
    }

    /// 当前范围窗口内的 API 等价成本（美元），以及其中没有定价、因而未计入的模型。
    ///
    /// 这不是账单：日常用量走订阅，额度内并不按 token 收费。它回答的是
    /// 「同样这些量走官方 API 要花多少」，展示时必须照这个口径措辞。
    static func costTotal(rows: [ModelCategoryUsage], range: StatsRange,
                          now: Date = Date(),
                          table: [String: ModelPricing] = Pricing.table())
        -> (cost: Double, unpriced: Set<String>, pricedTokens: Int) {
        let inWindow = windowFilter(range: range, now: now)
        let windowed = rows.filter { inWindow($0.day) }
        let result = Pricing.total(rows: windowed, table: table)
        let priced = windowed
            .filter { Pricing.pricing(for: $0.model, in: table) != nil }
            .reduce(0) { $0 + $1.tokens }
        return (result.cost, result.unpriced, priced)
    }

    /// 卡片上那两行成本。口径与统计页完全一致：同一份 model×category 行，
    /// 同一张定价表——两处并排显示的数字对不上会比不显示更让人不安。
    ///
    /// token 数也取自这份行，而不是卡片上的 `tokensToday`：后者只算本机，
    /// 而金额在组了集群时是全集群的，混在一起就成了「用本机的量除全集群的钱」。
    static func costSummary(rows: [ModelCategoryUsage], now: Date = Date(),
                            table: [String: ModelPricing] = Pricing.table()) -> CostSummary {
        let today = StatusService.dayKey(now)
        let start = StatusService.dayKey(
            StatusService.aggregationCalendar.date(byAdding: .day, value: -29, to: now) ?? now)
        var summary = CostSummary()
        var unpriced: Set<String> = []
        for row in rows where row.day >= start {
            let modelPricing = Pricing.pricing(for: row.model, in: table)
            if modelPricing == nil {
                unpriced.insert(row.model)
            }
            let priced = modelPricing.flatMap { $0.rate(for: row.category) }
                .map { Double(row.tokens) / 1_000_000 * $0 }
            if priced == nil { summary.hasUnpriced = true }
            summary.monthCost += priced ?? 0
            summary.monthTokens += row.tokens
            if row.day == today {
                summary.todayCost += priced ?? 0
                summary.todayTokens += row.tokens
            }
        }
        summary.unpricedModels = unpriced.sorted()
        if !unpriced.isEmpty { summary.hasUnpriced = true }
        return summary
    }

    /// 金额覆盖了窗口内多大比例的 token。
    ///
    /// 分类明细可能缺席：还没升级的集群节点不发这份数据，历史回填也可能没跑完。
    /// 缺的那部分静静地不计入总额，金额就会比实际低而毫无征兆——所以覆盖率不足时
    /// 必须说出来。
    static func costCoverage(pricedTokens: Int, windowTokens: Int) -> Double {
        windowTokens > 0 ? min(1, Double(pricedTokens) / Double(windowTokens)) : 1
    }

    /// 缓存命中率与按官方 API 单价差估算的缓存净节省金额。
    /// 分母为输入类 token（`input + cache_read + cache_write`）；净节省金额 =
    /// `cache_read` 读取折扣减去 `cache_write` 写入溢价，非正值时归零（不虚报省钱）。
    static func cacheEfficiency(rows: [ModelCategoryUsage], range: StatsRange,
                                now: Date = Date(),
                                table: [String: ModelPricing] = Pricing.table()) -> CacheEfficiency? {
        let inWindow = windowFilter(range: range, now: now)
        var promptTokens = 0
        var cacheReadTokens = 0
        var netSavedCost = 0.0
        for row in rows where inWindow(row.day) && row.tokens > 0 {
            switch row.category {
            case "input":
                promptTokens += row.tokens
            case "cache_write":
                promptTokens += row.tokens
                if let pricing = Pricing.pricing(for: row.model, in: table) {
                    // 带符号累加价差，仅在最终合计处截零
                    netSavedCost -= Double(row.tokens) / 1_000_000 * (pricing.cacheWrite - pricing.input)
                }
            case "cache_read":
                promptTokens += row.tokens
                cacheReadTokens += row.tokens
                if let pricing = Pricing.pricing(for: row.model, in: table) {
                    netSavedCost += Double(row.tokens) / 1_000_000 * (pricing.input - pricing.cacheRead)
                }
            default:
                break
            }
        }
        guard promptTokens > 0, cacheReadTokens > 0 else { return nil }
        return CacheEfficiency(
            hitRate: Double(cacheReadTokens) / Double(promptTokens),
            cacheReadTokens: cacheReadTokens,
            savedCost: max(0, netSavedCost)
        )
    }

    /// 近 366 天的日历热力图（按周分列、每列 7 天从周日到周六），供年视图渲染。
    static func heatmapWeeks(rows: [DailyModelUsage], now: Date = Date()) -> [[HeatmapDay]] {
        let calendar = StatusService.aggregationCalendar
        var byDay: [String: Int] = [:]
        for row in rows where row.tokens > 0 {
            byDay[row.day, default: 0] += row.tokens
        }
        let today = calendar.startOfDay(for: now)
        guard let startDate = calendar.date(byAdding: .day, value: -365, to: today) else { return [] }
        // 向前补齐到周日（weekday == 1），保证每列严格 7 行对齐
        let startWeekday = calendar.component(.weekday, from: startDate) // 1 = Sun ... 7 = Sat
        let leadingPad = startWeekday - 1
        var dailyTotals: [(day: String, label: String, tokens: Int)] = []
        var maxTokens = 0
        for offset in 0...365 {
            guard let date = calendar.date(byAdding: .day, value: offset, to: startDate) else { continue }
            let key = StatusService.dayKey(date)
            let tokens = byDay[key] ?? 0
            if tokens > maxTokens { maxTokens = tokens }
            dailyTotals.append((key, key, tokens))
        }
        func level(for tokens: Int) -> Int {
            guard tokens > 0, maxTokens > 0 else { return 0 }
            let ratio = Double(tokens) / Double(maxTokens)
            if ratio >= 0.75 { return 4 }
            if ratio >= 0.50 { return 3 }
            if ratio >= 0.25 { return 2 }
            return 1
        }
        var flat: [HeatmapDay] = (0..<leadingPad).map {
            HeatmapDay(id: "pad-lead-\($0)", label: "", tokens: 0, level: 0, isInRange: false)
        }
        flat.append(contentsOf: dailyTotals.map {
            HeatmapDay(id: $0.day, label: $0.label, tokens: $0.tokens,
                       level: level(for: $0.tokens), isInRange: true)
        })
        let remainder = flat.count % 7
        if remainder != 0 {
            for i in 0..<(7 - remainder) {
                flat.append(HeatmapDay(id: "pad-tail-\(i)", label: "", tokens: 0, level: 0, isInRange: false))
            }
        }
        return stride(from: 0, to: flat.count, by: 7).map { Array(flat[$0..<($0 + 7)]) }
    }

    /// 金额文案。折算出来的等价成本一律按美元计——定价表就是美元标的。
    static func costText(_ cost: Double) -> String {
        UsageFormat.money(cost)
    }

    /// 统计页的图表用色：占比最大的一项用强调色，其余按名次取由深到浅的中性灰。
    static func highlightColor(rank: Int, accent: Color, theme: PanelTheme) -> Color {
        guard rank > 0 else { return accent }
        let steps = [0.62, 0.42, 0.28, 0.18]
        return theme.textSecondary.opacity(steps[min(rank, steps.count) - 1])
    }

    /// 本期用量比上一个等长周期多或少的比例。
    ///
    /// 只有「周」「月」能算：「日」没有读取昨天的小时数据，「年」没有再往前一年的数据。
    /// 每台有用量的设备都要有覆盖完整上一周期的记录，否则返回 nil：新装或新加入的机器会显示成大涨。
    static func trend(rows: [DailyModelUsage], range: StatsRange, now: Date = Date()) -> Double? {
        guard range == .week || range == .month else { return nil }
        let current = buckets(rows: rows, range: range, now: now)
        guard let shifted = StatusService.aggregationCalendar.date(byAdding: .day, value: -current.count, to: now)
        else { return nil }
        let previous = buckets(rows: rows, range: range, now: shifted)
        let before = previous.reduce(0) { $0 + $1.total }
        guard before > 0, let start = previous.first?.id, let today = current.last?.id else { return nil }
        let covered = Set(rows.filter { $0.day <= start }.map(\.nodeID))
        // 只看参与两期合计的设备；很久没用过、或时钟偏快只有未来记录的设备不影响比较。
        guard rows.allSatisfy({ $0.day < start || $0.day > today || covered.contains($0.nodeID) }) else { return nil }
        return Double(current.reduce(0) { $0 + $1.total } - before) / Double(before)
    }

    static func trendText(_ trend: Double) -> String {
        let percent = Int((trend * 100).rounded())
        return percent > 0 ? "↑ \(percent)%" : percent < 0 ? "↓ \(-percent)%" : tr("持平", "Flat")
    }

    /// 设备身份色。与模型配色分开：条形和图例点按模型着色，这一套只用在设备的图标
    /// 和占比徽章上，两者落在不同的视觉位置，不会互相冒充。
    static var devicePalette: [Color] { AppTheme.current.palette(dark: false).devicePalette }

    /// 设备占比区块的显示条件。
    ///
    /// 只要在集群里、又没有筛到单台，就给出占比，哪怕只有一台有用量。以前还要求
    /// 「至少两台有数据」，于是 Codex 这种只有一台在用的 provider 整块消失，而
    /// 「数据源」筛选器仍然显示——页面一边说这是多机环境，一边不给分布，读者只能
    /// 猜是坏了还是真没有。一张 100% 的卡片是个明确回答：其余机器没用过。
    ///
    /// 筛到单台时不显示：那时候占比只会是 100%，是同义反复。
    static func showsDeviceShare(clusterNodes: Int, filteredToOneHost: Bool,
                                 devicesWithUsage: Int) -> Bool {
        clusterNodes > 1 && !filteredToOneHost && devicesWithUsage > 0
    }

    /// 集群成员各自的身份色，按 nodeID 排序后依次取色。
    ///
    /// 先试过按 nodeID 哈希取色，实测四台机器里有三台撞成同一个颜色——6 个色位下
    /// 四台不撞的概率只有 28%，而「区分设备」正是这套颜色存在的理由。按排序位置分配
    /// 则在 6 台以内保证互不相同，且每台主机排出来的顺序一样，跨屏对照仍然成立。
    ///
    /// 代价是新增一台设备可能让排在它后面的颜色整体后移。成员变化是低频事件，
    /// 换来的是同一屏上永远不撞色。
    ///
    /// 取的是集群花名册而不是当前有用量的那几台：否则切一次时间范围，某台没用量的
    /// 设备一消失，剩下的颜色就会重排。
    static func deviceColors(for nodeIDs: [String]) -> [String: Color] {
        let ordered = Set(nodeIDs.filter { !$0.isEmpty }).sorted()
        return Dictionary(uniqueKeysWithValues: ordered.enumerated().map {
            ($0.element, devicePalette[$0.offset % devicePalette.count])
        })
    }

    /// 花名册之外的来源（尚未同步到的节点、无来源标记的本地行）落到哈希上：不保证
    /// 与别人不撞，但至少同一台设备每次都是同一个颜色。
    static func fallbackDeviceColor(_ nodeID: String?) -> Color {
        guard let nodeID, !nodeID.isEmpty else { return devicePalette[0] }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in nodeID.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return devicePalette[Int(hash % UInt64(devicePalette.count))]
    }
}

struct UsageStatsView: View {
    let provider: String
    let title: String
    let pet: [String]
    let accent: Color
    let theme: PanelTheme
    let clusterNodes: [ClusterNodeRecord]
    /// 默认是全局那一份。可注入是为了测试：渲染这个视图会读库，用共享实例就等于让
    /// 测试去开用户的真实数据库——读是小事，建表和写入不是。
    var store: UsageStore = .shared
    var layout: WorkspaceLayoutStyle = .compact
    var language: AppLanguage = AppLanguage.current
    var onSelectProvider: ((String) -> Void)? = nil
    var availableProviders: [String] = ["claude", "codex", "gemini"]
    let onBack: () -> Void

    @State private var range: StatsRange = .week
    @State private var rows: [DailyModelUsage] = []
    @State private var hourlyRows: [HourlyModelUsage] = []
    @State private var categoryRows: [DailyCategoryUsage] = []
    @State private var modelCategoryRows: [ModelCategoryUsage] = []
    /// 绑定节点 ID 的单主机分类行：渲染与异步提交都校验与 `effectiveNodeID` 一致，避免串台
    @State private var selectedNodeModelCategories: (nodeID: String, rows: [ModelCategoryUsage])?
    @State private var loaded = false
    @State private var hoveredBucket: String?
    @State private var hoveredHeatmapDay: HeatmapDay?
    @State private var selectedNodeID = ""

    var body: some View {
        let chartRows = effectiveNodeID.map { id in rows.filter { $0.nodeID == id } } ?? rows
        // 「日」档展示今日 24 小时分布，来源是小时行；其余档走天级行
        let chartHourly = effectiveNodeID.map { id in hourlyRows.filter { $0.nodeID == id } }
            ?? hourlyRows
        let buckets = range == .day
            ? UsageStats.hourlyBuckets(rows: chartHourly)
            : UsageStats.buckets(rows: chartRows, range: range)
        let order = UsageStats.modelOrder(buckets)
        let colors = Dictionary(uniqueKeysWithValues: order.enumerated().map {
            ($0.element, UsageStats.highlightColor(rank: $0.offset, accent: accent, theme: theme))
        })
        // 全范围的设备列表决定区块是否展示；悬停某个桶时明细跟随该桶，与 detail 口径一致
        let rangeDevices = range == .day
            ? UsageStats.deviceTotals(hourly: hourlyRows)
            : UsageStats.deviceTotals(rows: rows, range: range)
        let devices = hoveredBucket.map { bucket in
            range == .day
                ? UsageStats.deviceTotals(hourly: hourlyRows, bucketID: bucket)
                : UsageStats.deviceTotals(rows: rows, range: range, bucketID: bucket)
        } ?? rangeDevices
        let activeModelCategories: [ModelCategoryUsage] = {
            if let nodeID = effectiveNodeID {
                return selectedNodeModelCategories?.nodeID == nodeID
                    ? (selectedNodeModelCategories?.rows ?? []) : []
            }
            return modelCategoryRows
        }()
        let inWindow = UsageStats.windowFilter(range: range, now: Date())
        let pricedModels = Set(activeModelCategories.filter { inWindow($0.day) }.map(\.model))
        let yearHeatmapWeeks = range == .year ? UsageStats.heatmapWeeks(rows: chartRows) : []
        let hasHeatmapData = yearHeatmapWeeks.contains { $0.contains { $0.tokens > 0 } }
        return VStack(spacing: 12) {
            header
            if layout == .compact && clusterNodes.count > 1 { nodeFilter }
            if order.isEmpty && !hasHeatmapData {
                emptyState
            } else {
                if !order.isEmpty {
                    chart(buckets: buckets, order: order, colors: colors,
                          trend: UsageStats.trend(rows: chartRows, range: range))
                }
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 12) {
                        if layout == .regular && hasHeatmapData {
                            heatmapSection(weeks: yearHeatmapWeeks)
                        }
                        let columns = layout == .regular
                            ? AnyLayout(HStackLayout(alignment: .top, spacing: 20))
                            : AnyLayout(VStackLayout(spacing: 12))
                        columns {
                            VStack(spacing: 12) {
                                if !order.isEmpty {
                                    detail(buckets: buckets, order: order, colors: colors)
                                }
                                if layout == .compact && hasHeatmapData {
                                    heatmapSection(weeks: yearHeatmapWeeks)
                                }
                                if effectiveNodeID == nil {
                                    categorySection(
                                        UsageStats.categoryTotals(rows: categoryRows, range: range))
                                }
                            }
                            .frame(maxWidth: .infinity)
                            VStack(spacing: 12) {
                                costSection(
                                    UsageStats.costTotal(rows: activeModelCategories, range: range),
                                    cacheEfficiency: UsageStats.cacheEfficiency(rows: activeModelCategories, range: range),
                                    // 与金额同一个窗口的 token 总量，用来判断覆盖了多少
                                    windowTokens: buckets.reduce(0) { $0 + $1.total },
                                    pricedModels: pricedModels)
                                if UsageStats.showsDeviceShare(
                                    clusterNodes: clusterNodes.count,
                                    filteredToOneHost: effectiveNodeID != nil,
                                    devicesWithUsage: rangeDevices.count
                                ) {
                                    deviceSection(devices: devices, order: order, colors: colors,
                                                  heading: deviceHeading(buckets))
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(layout == .regular ? 16 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { load() }
        // backfill、5 分钟采集或集群同步落库后自动刷新，不必关闭重开统计页
        .onReceive(
            NotificationCenter.default
                .publisher(for: UsageStore.dataDidChangeNotification)
                .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
        ) { _ in load(silent: true) }
        .onChange(of: range) { value in
            Log.user("change \(provider) usage statistics range to \(value.rawValue)")
            hoveredBucket = nil
            hoveredHeatmapDay = nil
        }
        .onChange(of: selectedNodeID) { _ in
            hoveredBucket = nil
            hoveredHeatmapDay = nil
            loadSelectedNodeModelCategories()
        }
        .onChange(of: clusterNodes.map(\.nodeID)) { ids in
            // 选中的节点离开集群后清空选择，回退为全部主机
            if !selectedNodeID.isEmpty, !ids.contains(selectedNodeID) {
                selectedNodeID = ""
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        if layout == .regular {
            HStack(spacing: 8) {
                PixelPetView(art: pet, color: accent)
                    .frame(width: 24, height: 17)
                    .fixedSize()
                providerPicker
                Spacer(minLength: 0)
                rangePicker.fixedSize()
                if clusterNodes.count > 1 { nodePicker.frame(minWidth: 80, idealWidth: 96, maxWidth: 112) }
            }
            .controlSize(.small)
        } else {
            compactHeader
        }
    }

    private var providerPicker: some View {
        Picker(tr("客户端", "Client"), selection: Binding(
            get: { provider }, set: { onSelectProvider?($0) }
        )) {
            ForEach(availableProviders, id: \.self) { Text($0.capitalized).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    private var rangePicker: some View {
        Picker(tr("时间范围", "Time range"), selection: $range) {
            ForEach(StatsRange.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .id(language)
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: .infinity)
    }

    private var compactHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                PillButton(title: tr("返回", "Back"), icon: "chevron.left", theme: theme, action: onBack)
                PixelPetView(art: pet, color: accent)
                    .frame(width: 24, height: 17)
                Text(tr("\(title) 用量统计", "\(title) Usage"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(theme.textPrimary)
                Spacer()
            }
            rangePicker
        }
    }

    private var nodePicker: some View {
        Picker(tr("数据来源", "Data Source"), selection: $selectedNodeID) {
            Text(tr("全部主机", "All Hosts")).tag("")
            ForEach(clusterNodes) { node in
                Text(node.name).tag(node.nodeID)
            }
        }
        .labelsHidden()
    }

    private var nodeFilter: some View {
        HStack(spacing: 8) {
            Image(systemName: "laptopcomputer.and.arrow.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.textTertiary)
            Text(tr("数据来源", "Data Source"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.textSecondary)
            Spacer()
            nodePicker.frame(width: 150)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.bar")
                .font(.system(size: 22))
                .foregroundStyle(theme.textTertiary)
            Text(loaded ? tr("暂无\(title)历史用量", "No \(title) usage history yet")
                        : tr("正在读取用量数据…", "Loading usage data…"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.textSecondary)
            Text(tr("每日各模型的 token 用量会自动写入本地数据库",
                    "Daily per-model token usage is saved to a local database automatically"))
                .font(.system(size: 11))
                .foregroundStyle(theme.textTertiary)
        }
        .frame(maxWidth: .infinity, minHeight: 220)
    }

    private func chart(buckets: [StatsBucket], order: [String],
                       colors: [String: Color], trend: Double?) -> some View {
        let maxTotal = buckets.map(\.total).max() ?? 0
        let spacing: CGFloat = (range == .month || range == .day) ? 2 : 4
        return VStack(spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(tr("\(range.summaryTitle)用量", "Usage · \(range.summaryTitle)"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.textSecondary)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(UsageFormat.tokens(buckets.reduce(0) { $0 + $1.total }))
                            .font(.system(size: layout == .regular ? 32 : 24, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(theme.textPrimary)
                        Text("tokens").font(.system(size: 12)).foregroundStyle(theme.textSecondary)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    if let trend {
                        let days = range == .week ? 7 : 30
                        let text = tr("较前 \(days) 天 \(UsageStats.trendText(trend))",
                                      "\(UsageStats.trendText(trend)) vs prior \(days) days")
                        let note = tr("今天还没有结束", "today is still in progress")
                        StateBadge(text: text, color: theme.textSecondary)
                            .help(note)
                            .accessibilityLabel("\(text), \(note)")
                    }
                    if maxTotal > 0 {
                        Text(tr("峰值 \(UsageFormat.tokens(maxTotal))", "Peak \(UsageFormat.tokens(maxTotal))"))
                            .font(.system(size: 11))
                            .foregroundStyle(theme.textTertiary)
                    }
                }
            }
            .padding(.bottom, 8)
            HStack(alignment: .bottom, spacing: spacing) {
                ForEach(buckets) { bucket in
                    bar(bucket, maxTotal: maxTotal, order: order, colors: colors)
                }
            }
            .frame(height: 140)
            HStack(spacing: spacing) {
                ForEach(Array(buckets.enumerated()), id: \.element.id) { index, bucket in
                    Text(showsLabel(index: index, count: buckets.count) ? bucket.label : "")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func showsLabel(index: Int, count: Int) -> Bool {
        if range == .day { return index % 6 == 0 || index == count - 1 }
        return count <= 12 || index % 5 == 0 || index == count - 1
    }

    private func bar(_ bucket: StatsBucket, maxTotal: Int, order: [String],
                     colors: [String: Color]) -> some View {
        let total = bucket.total
        let chartHeight: CGFloat = 140
        let height = maxTotal > 0 ? chartHeight * CGFloat(total) / CGFloat(maxTotal) : 0
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            if total > 0 {
                VStack(spacing: 0) {
                    // 反转排序让总量最大的模型落在柱底
                    ForEach(order.reversed().filter { (bucket.models[$0] ?? 0) > 0 },
                            id: \.self) { model in
                        let tokens = bucket.models[model] ?? 0
                        let segmentHeight = max(1, height * CGFloat(tokens) / CGFloat(total))
                        Rectangle().fill(colors[model] ?? .gray).frame(height: segmentHeight)
                    }
                }
                .frame(height: max(2, height))
                .clipShape(RoundedRectangle(cornerRadius: 3))
            } else {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(theme.progressTrack)
                    .frame(height: 3)
            }
        }
        .frame(maxWidth: .infinity)
        .opacity(hoveredBucket == nil || hoveredBucket == bucket.id ? 1 : 0.4)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                hoveredBucket = bucket.id
            } else if hoveredBucket == bucket.id {
                hoveredBucket = nil
            }
        }
        .animation(.easeOut(duration: 0.12), value: hoveredBucket)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.barSummary(bucket, order: order))
    }

    /// 柱子的朗读文字：日期、总量、各模型占比。画面上这些在悬停明细里。
    static func barSummary(_ bucket: StatsBucket, order: [String]) -> String {
        ([bucket.label, "\(UsageFormat.tokens(bucket.total)) tokens"]
            + order.compactMap { model in
                guard let tokens = bucket.models[model], tokens > 0 else { return nil }
                return "\(model) \(percentText(tokens, of: bucket.total))"
            }).joined(separator: ", ")
    }

    private func detail(buckets: [StatsBucket], order: [String],
                        colors: [String: Color]) -> some View {
        let selected = hoveredBucket.flatMap { id in buckets.first { $0.id == id } }
        var models: [String: Int] = [:]
        if let selected {
            models = selected.models
        } else {
            for bucket in buckets {
                for (model, tokens) in bucket.models { models[model, default: 0] += tokens }
            }
        }
        let total = models.values.reduce(0, +)
        let heading = selected.map { "\($0.label) · \(UsageFormat.tokens($0.total)) tokens" }
            ?? tr("\(range.summaryTitle)模型占比 · 悬停柱状图看明细",
                  "\(range.summaryTitle) model share · hover bars for details")
        return VStack(alignment: .leading, spacing: 4) {
            Text(heading)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
            if total == 0 {
                Text(tr("该时段无用量", "No usage in this period"))
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary)
            }
            ForEach(order.filter { (models[$0] ?? 0) > 0 }, id: \.self) { model in
                let tokens = models[model] ?? 0
                HStack(spacing: 4) {
                    Circle().fill(colors[model] ?? .gray).frame(width: 6, height: 6)
                    Text(model)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(UsageFormat.tokens(tokens))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textTertiary)
                    Text(Self.percentText(tokens, of: total))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(theme.textSecondary)
                        .frame(width: 40, alignment: .trailing)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func heatmapSection(weeks: [[HeatmapDay]]) -> some View {
        if !weeks.isEmpty {
            let heading = hoveredHeatmapDay.map { day in
                day.tokens > 0
                    ? "\(day.label) · \(UsageFormat.tokens(day.tokens)) tokens"
                    : tr("\(day.label) · 无用量", "\(day.label) · No usage")
            } ?? tr("近一年每日活跃热力图 · 悬停查看单日", "365-day activity heatmap · hover a day")
            VStack(alignment: .leading, spacing: 4) {
                Text(heading)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.textSecondary)
                let cells = HStack(spacing: 2) {
                    ForEach(weeks.indices, id: \.self) { col in
                        VStack(spacing: 2) {
                            ForEach(weeks[col]) { day in
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(heatmapColor(day))
                                    .frame(width: layout == .compact ? 7 : nil, height: layout == .compact ? 7 : 11)
                                    .onHover { inside in
                                        guard day.isInRange else { return }
                                        if inside {
                                            hoveredHeatmapDay = day
                                        } else if hoveredHeatmapDay?.id == day.id {
                                            hoveredHeatmapDay = nil
                                        }
                                    }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
                if layout == .regular {
                    cells
                } else {
                    ScrollView(.horizontal, showsIndicators: false) { cells }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func heatmapColor(_ day: HeatmapDay) -> Color {
        guard day.isInRange else { return Color.clear }
        switch day.level {
        case 0: return theme.progressTrack
        case 1: return accent.opacity(theme.dark ? 0.28 : 0.22)
        case 2: return accent.opacity(theme.dark ? 0.50 : 0.45)
        case 3: return accent.opacity(theme.dark ? 0.75 : 0.72)
        default: return accent
        }
    }

    /// Token 分类区块：占比条 + 各分类数量与百分比。分类数据仅本机记录，
    /// 按官方 API 价折算的等价成本。措辞必须点明是折算：这些用量走的是订阅，
    /// 显示成「费用」会被当成已经扣过的钱。没有定价的模型要说出来，
    /// 否则残缺的总额会被当成全部。
    @ViewBuilder
    private func costSection(_ result: (cost: Double, unpriced: Set<String>, pricedTokens: Int),
                             cacheEfficiency: CacheEfficiency? = nil,
                             windowTokens: Int, pricedModels: Set<String>) -> some View {
        let coverage = UsageStats.costCoverage(pricedTokens: result.pricedTokens,
                                               windowTokens: windowTokens)
        if result.cost > 0 || !result.unpriced.isEmpty || cacheEfficiency != nil {
            VStack(alignment: .leading, spacing: 4) {
                if result.cost > 0 || !result.unpriced.isEmpty {
                    HStack(spacing: 4) {
                        Text(tr("\(range.summaryTitle) API 等价成本",
                                "\(range.summaryTitle) API-equivalent cost"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(theme.textSecondary)
                        Spacer()
                        Text(UsageStats.costText(result.cost))
                            .font(.system(size: 15, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(theme.textPrimary)
                    }
                }
                if let eff = cacheEfficiency {
                    HStack(spacing: 4) {
                        Text(tr("缓存命中率", "Cache hit rate"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(theme.textSecondary)
                        Spacer()
                        Text(eff.savedCost > 0
                             ? tr(String(format: "%.1f%% · 节省 %@", eff.hitRate * 100, UsageStats.costText(eff.savedCost)),
                                  String(format: "%.1f%% · saved %@", eff.hitRate * 100, UsageStats.costText(eff.savedCost)))
                             : String(format: "%.1f%%", eff.hitRate * 100))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(theme.textSecondary)
                    }
                }
                Text(tr("按官方 API 价折算，非订阅实际扣费",
                        "Converted at list API prices — not what your subscription charged"))
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary)
                if coverage < 0.995 {
                    Text(tr(
                        "只覆盖了本区间 \(Int((coverage * 100).rounded()))% 的 token："
                            + "尚未升级的设备不提供分类明细，实际金额更高",
                        "Covers only \(Int((coverage * 100).rounded()))% of this range's tokens — "
                            + "devices not yet upgraded send no breakdown, so the real figure is higher"
                    ))
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary)
                }
                let table = Pricing.table()
                ForEach(pricedModels.sorted().filter { Pricing.isEstimated($0, in: table) }, id: \.self) { model in
                    Text(UsageReceipt.estimateNote(model))
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textTertiary)
                }
                if !result.unpriced.isEmpty {
                    Text(tr("未计入无公开定价的模型：\(result.unpriced.sorted().joined(separator: "、"))",
                            "Excludes models with no published price: "
                                + result.unpriced.sorted().joined(separator: ", ")))
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textTertiary)
                }
            }
        }
    }

    /// 从启用后随 5 分钟采集按天累积，历史日期不回填
    @ViewBuilder
    private func categorySection(_ totals: [String: Int]) -> some View {
        let order = UsageStats.categoryOrder.filter { (totals[$0.key] ?? 0) > 0 }
        let ranked = order.map(\.key).sorted { (totals[$0] ?? 0) > (totals[$1] ?? 0) }
        let entries = order.map { item -> (label: String, color: Color, tokens: Int) in
            (item.label, UsageStats.highlightColor(rank: ranked.firstIndex(of: item.key) ?? 0, accent: accent, theme: theme),
             totals[item.key] ?? 0)
        }
        let total = entries.reduce(0) { $0 + $1.tokens }
        if total > 0 {
            VStack(alignment: .leading, spacing: 8) {
                Text(tr("\(range.summaryTitle) Token 分类", "\(range.summaryTitle) token categories"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.textSecondary)
                GeometryReader { geo in
                    HStack(spacing: 1) {
                        ForEach(entries.indices, id: \.self) { index in
                            Rectangle().fill(entries[index].color)
                                .frame(width: geo.size.width * CGFloat(entries[index].tokens)
                                    / CGFloat(max(1, total)))
                        }
                    }
                    .clipShape(Capsule())
                }
                .frame(height: 5)
                ForEach(entries.indices, id: \.self) { index in
                    let entry = entries[index]
                    HStack(spacing: 4) {
                        Circle().fill(entry.color).frame(width: 6, height: 6)
                        Text(entry.label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(theme.textPrimary)
                        Spacer()
                        Text(UsageFormat.tokens(entry.tokens))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(theme.textTertiary)
                        Text(Self.categoryPercentText(entry.tokens, of: total))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(theme.textSecondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 分类占比保留一位小数；缓存读取通常占绝对多数，整数百分比会把其余项挤成 0%
    static func categoryPercentText(_ tokens: Int, of total: Int) -> String {
        guard total > 0, tokens > 0 else { return "0%" }
        let percent = Double(tokens) / Double(total) * 100
        return percent < 0.1 ? "<0.1%" : String(format: "%.1f%%", percent)
    }

    /// 悬停某个桶时标题跟随该桶，与 detail 的标题口径一致
    private func deviceHeading(_ buckets: [StatsBucket]) -> String {
        let hovered = hoveredBucket.flatMap { id in buckets.first { $0.id == id } }
        return hovered.map { tr("\($0.label) 设备占比", "\($0.label) device share") }
            ?? tr("\(range.summaryTitle)设备占比", "\(range.summaryTitle) device share")
    }

    private func deviceSection(devices: [DeviceUsage], order: [String],
                               colors: [String: Color], heading: String) -> some View {
        let total = devices.reduce(0) { $0 + $1.total }
        let identities = UsageStats.deviceColors(for: clusterNodes.map(\.nodeID))
        return VStack(alignment: .leading, spacing: 8) {
            Text(heading)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
            if devices.isEmpty {
                Text(tr("该时段无用量", "No usage in this period"))
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary)
            }
            ForEach(devices) { device in
                deviceCard(device, order: order, colors: colors, clusterTotal: total,
                           identity: device.nodeID.flatMap { identities[$0] }
                               ?? UsageStats.fallbackDeviceColor(device.nodeID))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 每台设备一个身份色。原本图标和徽章都用 provider 的强调色，于是同一屏上的
    /// 几台机器长得一模一样，只能靠读名字区分。
    private func deviceCard(_ device: DeviceUsage, order: [String],
                            colors: [String: Color], clusterTotal: Int,
                            identity: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(identity)
                Text(deviceName(device.nodeID))
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(UsageFormat.tokens(device.total))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                Text(Self.percentText(device.total, of: clusterTotal))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(identity)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(identity.opacity(theme.dark ? 0.22 : 0.12)))
            }
            // 迷你比例条：按模型着色，与上方模型图例配色一致
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(order.filter { (device.models[$0] ?? 0) > 0 }, id: \.self) { model in
                        Rectangle().fill(colors[model] ?? .gray)
                            .frame(width: geo.size.width * CGFloat(device.models[model] ?? 0)
                                / CGFloat(max(1, device.total)))
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 4)
            ForEach(order.filter { (device.models[$0] ?? 0) > 0 }, id: \.self) { model in
                let tokens = device.models[model] ?? 0
                HStack(spacing: 4) {
                    Circle().fill(colors[model] ?? .gray)
                        .frame(width: 5, height: 5)
                    Text(model)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(UsageFormat.tokens(tokens))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textTertiary)
                    // 该设备内的模型占比，而非全集群占比
                    Text(Self.percentText(tokens, of: device.total))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textTertiary)
                        .frame(width: 40, alignment: .trailing)
                }
            }
        }
        .padding(8)
        .sectionCard(theme)
    }

    private func deviceName(_ nodeID: String?) -> String {
        guard let nodeID else { return tr("本机", "This Host") }
        return clusterNodes.first { $0.nodeID == nodeID }?.name
            ?? tr("未知设备 \(nodeID.prefix(8))", "Unknown device \(nodeID.prefix(8))")
    }

    static func percentText(_ tokens: Int, of total: Int) -> String {
        guard total > 0 else { return "0%" }
        return "\(Int((Double(tokens) / Double(total) * 100).rounded()))%"
    }

    /// 选中的节点若已离开集群，则回退为全部主机，避免统计停留在已消失节点上
    private var effectiveNodeID: String? {
        clusterNodes.contains { $0.nodeID == selectedNodeID } ? selectedNodeID : nil
    }

    private func load(silent: Bool = false) {
        let since = StatusService.dayKey(
            StatusService.aggregationCalendar.date(byAdding: .day, value: -366, to: Date()) ?? Date())
        let provider = provider
        let nodeID = effectiveNodeID
        if !silent { loaded = false }
        let today = StatusService.dayKey(Date())
        // 集群启用时 usage() 返回全节点带 nodeID 的行，节点筛选在内存中完成
        DispatchQueue.global(qos: .userInitiated).async {
            let result = store.usage(provider: provider, since: since)
            let hourly = store.hourlyUsage(provider: provider, day: today)
            let categories = store.categoryUsage(provider: provider, since: since)
            let modelCategories = store.modelCategoryUsage(provider: provider, since: since)
            let nodeModelCategories = nodeID.map {
                store.clusterModelCategoryUsage(provider: provider, since: since, nodeID: $0)
            }
            DispatchQueue.main.async {
                rows = result
                hourlyRows = hourly
                categoryRows = categories
                modelCategoryRows = modelCategories
                if let nodeID, let nodeModelCategories, effectiveNodeID == nodeID {
                    selectedNodeModelCategories = (nodeID, nodeModelCategories)
                } else if effectiveNodeID == nil {
                    selectedNodeModelCategories = nil
                }
                loaded = true
            }
        }
    }

    private func loadSelectedNodeModelCategories() {
        guard let nodeID = effectiveNodeID else {
            selectedNodeModelCategories = nil
            return
        }
        // 切换主机时立刻清空旧节点分类数据，防止新查询返回前短暂显示上一台机器的成本与缓存率
        if selectedNodeModelCategories?.nodeID != nodeID {
            selectedNodeModelCategories = nil
        }
        let since = StatusService.dayKey(
            StatusService.aggregationCalendar.date(byAdding: .day, value: -366, to: Date()) ?? Date())
        let provider = provider
        DispatchQueue.global(qos: .userInitiated).async {
            let filtered = store.clusterModelCategoryUsage(provider: provider, since: since, nodeID: nodeID)
            DispatchQueue.main.async {
                if effectiveNodeID == nodeID {
                    selectedNodeModelCategories = (nodeID, filtered)
                }
            }
        }
    }
}
