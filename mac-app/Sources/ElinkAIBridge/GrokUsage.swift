import Foundation

/// Grok 命令行（`~/.grok`）的订阅额度和本机用量。
///
/// 登录信息只读不刷新：刷新会换掉 refresh token，可能让 grok 自己掉登录。
/// access token 过期后，改用 grok 日志里最近一次查到的额度。
enum GrokUsage {
    static let defaultHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".grok")

    struct Login: Equatable {
        let token: String
        let expiresAt: Date?
        let userID: String?
        let email: String?
        /// Grok 2 改用 Cursor 账号登录，额度也要向 Cursor 查。
        var isCursor = false

        var isValid: Bool { expiresAt.map { $0 > Date() } ?? true }
    }

    struct Turn: Equatable {
        let id: String
        let date: Date
        let model: String
        let tokens: Int
        /// xAI 自己记的 API 等价费用（美元），旧版日志没有。
        let cost: Double?
    }

    // MARK: - 额度

    /// 按使用顺序排列：没过期的 xAI 登录、Cursor 登录、已过期的 xAI 登录。
    static func logins(in home: URL) -> [Login] {
        guard let data = try? Data(contentsOf: home.appendingPathComponent("auth.json")),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        // 同一个文件里可能有 xAI、Cursor、企业 SSO 等多份登录，各自的 token 只能发给签发方
        func login(issuer: String, isCursor: Bool) -> Login? {
            let entry = entries.values.compactMap { $0 as? [String: Any] }.first { $0["oidc_issuer"] as? String == issuer }
            guard let entry, let token = entry["key"] as? String, !token.isEmpty else { return nil }
            return Login(token: token, expiresAt: (entry["expires_at"] as? String).flatMap(UsageFetcher.isoDate),
                         userID: entry["user_id"] as? String, email: entry["email"] as? String, isCursor: isCursor)
        }
        let xai = login(issuer: "https://auth.x.ai", isCursor: false)
        let cursor = login(issuer: "https://cursor.com", isCursor: true)
        return (xai?.isValid == true ? [xai, cursor] : [cursor, xai]).compactMap { $0 }
    }

    static func request(token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits")!)
        request.timeoutInterval = 10
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// Cursor 面板的只读查询，新版 grok 也用同一个服务。
    static func cursorRequest(_ method: String, token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/\(method)")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.timeoutInterval = 10
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        return request
    }

    /// 接口只给周期的起止毫秒数，按长度区分周额度和月额度。
    static func cursorQuota(_ json: [String: Any], fetchedAt: Date) -> ProviderUsage? {
        guard let plan = json["planUsage"] as? [String: Any],
              let start = (json["billingCycleStart"] as? String).flatMap(Double.init),
              let end = (json["billingCycleEnd"] as? String).flatMap(Double.init), end > start, end - start < 400 * 86_400_000,
              // 已结束或离谱的周期当作解析失败，保留缓存
              end / 1000 > fetchedAt.timeIntervalSince1970, end / 1000 < fetchedAt.timeIntervalSince1970 + 400 * 86_400 else { return nil }
        return quota(["currentPeriod": ["type": end - start <= 8 * 86_400_000 ? "USAGE_PERIOD_TYPE_WEEKLY" : "USAGE_PERIOD_TYPE_MONTHLY",
                                        "end": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: end / 1000))],
                      "creditUsagePercent": plan["totalPercentUsed"] ?? 0.0], fetchedAt: fetchedAt)
    }

    static func quota(_ config: [String: Any], fetchedAt: Date) -> ProviderUsage? {
        guard let period = config["currentPeriod"] as? [String: Any], let kind = period["type"] as? String,
              let end = (period["end"] as? String).flatMap(UsageFetcher.isoDate) else { return nil }
        // 用量为 0 时接口会省略这个字段
        guard let percent = (config["creditUsagePercent"] ?? 0.0) as? Double, (0...1000).contains(percent) else { return nil }
        let window = UsageWindow(percent: percent, resetAt: end).discardingIfExpired(at: fetchedAt)
        var usage = ProviderUsage(fetchedAt: fetchedAt)
        if kind == "USAGE_PERIOD_TYPE_WEEKLY" {
            usage.weekly = window
        } else {
            let title = kind == "USAGE_PERIOD_TYPE_MONTHLY" ? tr("月额度", "Monthly") : tr("额度", "Quota")
            usage.scopedLimits = [ScopedLimit(id: "grok-period", title: title, window: window)]
        }
        return usage
    }

    /// grok 每次查额度都会记日志。套餐名只有这里有，接口不返回。
    /// 额度行不带账号，用它前面最近一条带 `user_id` 的记录核对归属。
    static func lastLogged(in home: URL, userID: String?) -> ProviderUsage? {
        let file = home.appendingPathComponent("logs/unified.jsonl")
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              let hit = data.range(of: Data("\"billing: fetched credits config\"".utf8), options: .backwards) else { return nil }
        let key = Data("\"user_id\":\"".utf8)
        guard let userID, let mark = data.range(of: key, options: .backwards, in: data.startIndex..<hit.lowerBound),
              data[mark.upperBound...].starts(with: Data("\(userID)\"".utf8)) else { return nil }
        let newline = UInt8(ascii: "\n")
        let start = data[..<hit.lowerBound].lastIndex(of: newline).map { $0 + 1 } ?? data.startIndex
        let end = data[hit.upperBound...].firstIndex(of: newline) ?? data.endIndex
        guard let line = try? JSONSerialization.jsonObject(with: data[start..<end]) as? [String: Any],
              let at = (line["ts"] as? String).flatMap(UsageFetcher.isoDate),
              let context = line["ctx"] as? [String: Any],
              let config = context["config"] as? [String: Any],
              var usage = quota(config, fetchedAt: at) else { return nil }
        usage.plan = UsagePlan.normalize(context["subscriptionTier"] as? String)
        return usage
    }

    // MARK: - 本机用量

    static func sessionFiles(in home: URL) -> [URL] {
        let fm = FileManager.default
        func children(_ url: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        }
        // Grok 2 换了存储位置。它接手旧会话时不会把旧用量抄过来，两边都要读
        return (children(home.appendingPathComponent("sessions")).flatMap(children)
            .map { $0.appendingPathComponent("updates.jsonl") }
            + children(home.appendingPathComponent("agent-host/sessions")).map { $0.appendingPathComponent("usage.json") })
            .filter { fm.fileExists(atPath: $0.path) }
    }

    static func turns(in file: URL) -> [Turn]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return file.lastPathComponent == "usage.json" ? hostTurns(data) : turns(data)
    }

    /// Grok 2 每个会话一个 `usage.json`，逐轮列出各模型的 token，不记费用。
    static func hostTurns(_ data: Data) -> [Turn] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let turns = object["turns"] as? [[String: Any]] else { return [] }
        return turns.flatMap { turn -> [Turn] in
            guard let ended = turn["endedAt"] as? String, let date = UsageFetcher.isoDate(ended) else { return [] }
            return modelTurns(turn, id: turn["turnId"] as? String ?? ended, date: date)
        }
    }

    /// 每轮对话结束时写一条 `turn_completed`，带这一轮各模型的 token 和费用。
    static func turns(_ data: Data) -> [Turn] {
        let marker = Data("\"turn_completed\"".utf8)
        return data.split(separator: UInt8(ascii: "\n")).flatMap { line -> [Turn] in
            guard line.range(of: marker) != nil,
                  let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let seconds = (object["timestamp"] as? NSNumber)?.doubleValue,
                  let update = (object["params"] as? [String: Any])?["update"] as? [String: Any],
                  update["sessionUpdate"] as? String == "turn_completed",
                  let usage = update["usage"] as? [String: Any] else { return [] }
            return modelTurns(usage, id: update["prompt_id"] as? String ?? "\(seconds)",
                              date: Date(timeIntervalSince1970: seconds))
        }
    }

    private static func modelTurns(_ usage: [String: Any], id: String, date: Date) -> [Turn] {
        (usage["modelUsage"] as? [String: Any] ?? [:]).compactMap { model, value in
            // 异常值会让整条在线状态通不过同步校验，连带其他服务的额度也发不出去
            guard !model.isEmpty, !model.utf8.contains(0), let usage = value as? [String: Any],
                  let tokens = (usage["totalTokens"] as? NSNumber)?.intValue,
                  (1...1_000_000_000).contains(tokens) else { return nil }
            let cost = (usage["costUsdTicks"] as? NSNumber).map { $0.doubleValue / 1e10 }
            return Turn(id: "\(id)|\(model)", date: date, model: model,
                        tokens: tokens, cost: cost.flatMap { (0...100_000).contains($0) ? $0 : nil })
        }
    }

    /// 恢复或分叉的会话会带着旧记录，同一轮只算一次。
    static func unique(_ turns: [Turn]) -> [Turn] {
        var seen = Set<String>()
        return turns.filter { seen.insert($0.id).inserted }
    }

    /// 日期 → 模型 → 当天用量。随在线状态同步给同账户的其他机器。
    typealias Days = [String: [String: DayUsage]]

    struct DayUsage: Codable, Equatable {
        var tokens = 0
        var cost = 0.0
        /// 有些轮次没记费用，`cost` 偏低。
        var unpriced = false
    }

    static func days(_ turns: [Turn], since: Date) -> Days {
        var days: Days = [:]
        for turn in turns where turn.date >= since {
            add(DayUsage(tokens: turn.tokens, cost: turn.cost ?? 0, unpriced: turn.cost == nil),
                to: &days[StatusService.dayKey(turn.date), default: [:]][turn.model, default: DayUsage()])
        }
        return days
    }

    static func merged(_ all: [Days]) -> Days {
        var result: Days = [:]
        for (day, models) in all.joined() {
            // 局域网对端的数据没有经过云同步的校验，过大的数会让加法溢出
            for (model, usage) in models
            where (0...1_000_000_000_000).contains(usage.tokens) && (0...1e9).contains(usage.cost) {
                add(usage, to: &result[day, default: [:]][model, default: DayUsage()])
            }
        }
        return result
    }

    private static func add(_ usage: DayUsage, to total: inout DayUsage) {
        total.tokens += usage.tokens
        total.cost += usage.cost
        total.unpriced = total.unpriced || usage.unpriced
    }

    /// 今日和近 30 天。远端的数据可能是几天前发来的，所以这里再按日期过滤。
    static func costSummary(_ days: Days, now: Date) -> CostSummary {
        let today = StatusService.dayKey(now)
        let since = StatusService.dayKey(monthStart(now))
        var summary = CostSummary()
        var unpriced = Set<String>()
        for (day, models) in days where day >= since && day <= today {
            for (model, usage) in models {
                summary.monthTokens += usage.tokens
                summary.monthCost += usage.cost
                if usage.unpriced { unpriced.insert(model) }
                if day == today {
                    summary.todayTokens += usage.tokens
                    summary.todayCost += usage.cost
                }
            }
        }
        summary.unpricedModels = unpriced.sorted()
        summary.hasUnpriced = !unpriced.isEmpty
        return summary
    }

    static func monthStart(_ now: Date) -> Date {
        let calendar = StatusService.aggregationCalendar
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -29, to: today) ?? today
    }
}
