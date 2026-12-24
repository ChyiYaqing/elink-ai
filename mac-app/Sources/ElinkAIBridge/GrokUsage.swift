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

    static func login(in home: URL) -> Login? {
        guard let data = try? Data(contentsOf: home.appendingPathComponent("auth.json")),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        // 同一个文件里还会有 Cursor、企业 SSO 等登录，它们的 token 不能发给 xAI
        let entry = entries.values.compactMap { $0 as? [String: Any] }
            .first { $0["oidc_issuer"] as? String == "https://auth.x.ai" }
        guard let entry, let token = entry["key"] as? String, !token.isEmpty else { return nil }
        return Login(token: token, expiresAt: (entry["expires_at"] as? String).flatMap(UsageFetcher.isoDate),
                     userID: entry["user_id"] as? String, email: entry["email"] as? String)
    }

    static func request(token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits")!)
        request.timeoutInterval = 10
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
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
        return children(home.appendingPathComponent("sessions")).flatMap(children)
            .map { $0.appendingPathComponent("updates.jsonl") }
            .filter { fm.fileExists(atPath: $0.path) }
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
                  let models = (update["usage"] as? [String: Any])?["modelUsage"] as? [String: Any] else { return [] }
            let turn = update["prompt_id"] as? String ?? "\(seconds)"
            return models.compactMap { model, value in
                guard let usage = value as? [String: Any],
                      let tokens = (usage["totalTokens"] as? NSNumber)?.intValue, tokens > 0 else { return nil }
                return Turn(id: "\(turn)|\(model)", date: Date(timeIntervalSince1970: seconds), model: model,
                            tokens: tokens, cost: (usage["costUsdTicks"] as? NSNumber).map { $0.doubleValue / 1e10 })
            }
        }
    }

    /// 恢复或分叉的会话会带着旧记录，同一轮只算一次。
    static func unique(_ turns: [Turn]) -> [Turn] {
        var seen = Set<String>()
        return turns.filter { seen.insert($0.id).inserted }
    }

    static func costSummary(_ turns: [Turn], today: Date, monthStart: Date) -> CostSummary {
        var summary = CostSummary()
        var unpriced = Set<String>()
        for turn in turns where turn.date >= monthStart {
            summary.monthTokens += turn.tokens
            summary.monthCost += turn.cost ?? 0
            if turn.cost == nil { unpriced.insert(turn.model) }
            if turn.date >= today {
                summary.todayTokens += turn.tokens
                summary.todayCost += turn.cost ?? 0
            }
        }
        summary.unpricedModels = unpriced.sorted()
        summary.hasUnpriced = !unpriced.isEmpty
        return summary
    }
}
