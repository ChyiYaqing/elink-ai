import Foundation

struct QuotaAccount: Codable, Equatable, Identifiable {
    let id: String
    var label: String
    var usage: ProviderUsage
    var unidentified: Bool? = nil
    var sourceNode: String? = nil
    var email: String? = nil
    var plan: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, label, usage, unidentified, sourceNode, email, plan
    }

    init(id: String, label: String, usage: ProviderUsage,
         unidentified: Bool? = nil, sourceNode: String? = nil, email: String? = nil,
         plan: String? = nil) {
        self.id = id
        self.label = label
        let resolvedPlan = unidentified == true
            ? nil
            : (UsagePlan.normalize(plan) ?? UsagePlan.normalize(usage.plan))
        var normalizedUsage = usage
        normalizedUsage.plan = resolvedPlan
        self.usage = normalizedUsage
        self.unidentified = unidentified
        self.sourceNode = sourceNode
        self.email = unidentified == true ? nil : email.flatMap(AccountCrypto.normalizedEmail)
        self.plan = resolvedPlan
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        label = try container.decode(String.self, forKey: .label)
        var decodedUsage = try container.decode(ProviderUsage.self, forKey: .usage)
        unidentified = try container.decodeIfPresent(Bool.self, forKey: .unidentified)
        sourceNode = try container.decodeIfPresent(String.self, forKey: .sourceNode)
        let rawEmail = (try? container.decodeIfPresent(String.self, forKey: .email)) ?? nil
        email = unidentified == true ? nil : rawEmail.flatMap(AccountCrypto.normalizedEmail)
        let rawPlan = (try? container.decodeIfPresent(String.self, forKey: .plan)) ?? nil
        let resolvedPlan = unidentified == true
            ? nil
            : (UsagePlan.normalize(rawPlan) ?? UsagePlan.normalize(decodedUsage.plan))
        decodedUsage.plan = resolvedPlan
        usage = decodedUsage
        plan = resolvedPlan
    }

    var displayName: String { email ?? label }

    // The safe label is also available on peers, where collector metadata is absent.
    var geminiProduct: String? {
        guard id.hasPrefix("auto-") else { return nil }
        return ["Antigravity", "Gemini CLI"].first { label == QuotaIdentity.automaticLabel(id, product: $0) }
    }

    var status: AgentStatus {
        var value = AgentStatus()
        value.quota = usage
        if value.quota.plan == nil { value.quota.plan = plan }
        return value
    }

    func current(at now: Date) -> Self {
        var copy = self
        copy.usage = UsageFetcher.discardingExpiredWindows(usage, now: now)
        if let date = usage.fetchedAt {
            let age = now.timeIntervalSince(date)
            if age > UsageFetcher.antigravityCacheFreshness { copy.usage.isCached = true }
            if age > 6 * 3600 {
                if usage.primary.resetAt == nil { copy.usage.primary = UsageWindow() }
                if usage.weekly.resetAt == nil { copy.usage.weekly = UsageWindow() }
                copy.usage.scopedLimits.removeAll { $0.window.resetAt == nil }
            }
        }
        return copy
    }

    static func valid(id: String, label: String) -> Bool {
        (1...32).contains(id.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        } && (1...24).contains(label.count) && label == label.trimmingCharacters(in: .whitespaces)
            && label.allSatisfy { $0.isLetter || $0.isNumber || " -_".contains($0) }
    }
}

enum QuotaIdentity {
    // Keep identity and token binding separate. Different credentials for the
    // same authenticated account can produce the same published account ID.
    static func account(_ source: String, parts: [String?]) -> String? {
        let ids = parts.compactMap { $0 }
        guard ids.count == parts.count, !ids.isEmpty,
              ids.allSatisfy({ part in
                  (1...160).contains(part.utf8.count) && part.utf8.allSatisfy {
                      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                          || [45, 46, 58, 95, 124].contains($0)
                  }
              }) else { return nil }
        return "auto-" + fingerprint([source] + ids)
    }

    static func antigravity(email: String?) -> String? {
        guard let email = email.flatMap(AccountCrypto.normalizedEmail) else { return nil }
        // Both self-identifying snapshots and stable CLI logins use this
        // digest, protected with the cluster key before any publication.
        return fingerprint(["antigravity", email])
    }

    static func fingerprint(_ parts: [String]) -> String {
        ClusterCrypto.sha256(Data(parts.joined(separator: "\0").utf8))
            .prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func bound(_ usage: ProviderUsage, source: String, binding: String? = nil,
                      ownerID: String? = nil) -> ProviderUsage {
        var value = usage
        value.quotaOwnerID = ownerID
        value.quotaSource = source + (binding.map { ":" + fingerprint([$0]) } ?? "")
        return value
    }

    static func automaticLabel(_ id: String, product: String? = nil) -> String {
        let prefix = product ?? tr("账号", "Account")
        return "\(prefix) \(id.suffix(6).uppercased())"
    }

    static func automatic(_ usage: ProviderUsage,
                          protect: (String) -> String) -> QuotaAccount? {
        guard let identity = usage.quotaOwnerID else { return nil }
        let id = protect(identity)
        let product: String?
        switch usage.quotaSource?.split(separator: ":").first {
        case "antigravity-live", "antigravity-statusline": product = "Antigravity"
        case "gemini-code-assist": product = "Gemini CLI"
        default: product = nil
        }
        let label = automaticLabel(id, product: product)
        return QuotaAccount(id: id, label: label, usage: usage, email: usage.accountEmail, plan: usage.plan)
    }

    static func nodeLabel(_ nodeID: String, name: String) -> String {
        let safe = name.contains("@") ? "" : String(name.map {
            $0.isLetter || $0.isNumber || " -_".contains($0) ? $0 : " "
        }.prefix(24)).trimmingCharacters(in: .whitespaces)
        return safe.isEmpty ? "Node \(fingerprint([nodeID]).suffix(6))" : safe
    }

    static func node(_ nodeID: String, name: String, usage: ProviderUsage) -> QuotaAccount {
        QuotaAccount(id: "node-" + fingerprint([nodeID]), label: nodeLabel(nodeID, name: name),
                     usage: usage, unidentified: true)
    }
}

struct QuotaConfiguration {
    struct Profile: Decodable {
        let id: String
        let label: String
        let source: String
        let path: String?

        var file: String? {
            path.map { ($0 as NSString).expandingTildeInPath }.map { ($0 as NSString).standardizingPath }
        }
    }

    var profiles: [String: [Profile]] = [:]
    var invalid = false

    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ElinkAI/accounts.json")

    /// Loaded once at launch. A broken opt-in file must not silently read the default login.
    static func load(from url: URL = url) -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        let failure = Self(invalid: true)
        guard let data = try? Data(contentsOf: url),
              let profiles = try? JSONDecoder().decode([String: [Profile]].self, from: data) else {
            return failure
        }
        for (provider, rows) in profiles {
            guard ["claude", "codex", "gemini"].contains(provider), (1...8).contains(rows.count),
                  Set(rows.map(\.id)).count == rows.count,
                  Set(rows.map { $0.file.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() } }).count == rows.count else { return failure }
            for row in rows {
                guard QuotaAccount.valid(id: row.id, label: row.label) else { return failure }
                if row.source == "keychain", provider == "claude", row.path == nil { continue }
                guard row.file?.hasPrefix("/") == true,
                      row.source == "oauth" || (row.source == "statusline" && provider != "codex")
                else { return failure }
            }
        }
        return Self(profiles: profiles)
    }
}

/// One serial client per profile. No token discovery, fallback or provider-global cache
/// is consulted by this lane; in particular two Gemini logins can't share a project ID.
final class AccountPoller {
    private let provider: String
    private let profile: QuotaConfiguration.Profile
    private let cache: UsageStore?
    private let queue = DispatchQueue(label: "ai.elink.account", qos: .utility)
    private let lock = NSLock()
    private var last: ProviderUsage? = ProviderUsage()
    private var nextAllowed = Date.distantPast
    private let request: (URLRequest) -> UsageFetcher.HTTPOutcome?
    private var client: UsageFetcher?
    private var binding: String?

    init(provider: String, profile: QuotaConfiguration.Profile, cache: UsageStore?,
         request: @escaping (URLRequest) -> UsageFetcher.HTTPOutcome?) {
        self.provider = provider
        self.profile = profile
        self.cache = cache
        self.request = request
    }

    var snapshot: QuotaAccount? {
        guard let usage = lock.holding({ last }) else { return nil }
        return QuotaAccount(id: profile.id, label: profile.label, usage: usage).current(at: Date())
    }

    func poll(force: Bool, group: DispatchGroup) {
        queue.async(group: group) { [self] in
            guard force || Date() >= nextAllowed else { return }
            let fresh = read()
            let delay = UsageFetcher.backoffInterval(retryAfter: client?.takeRetryAfter(),
                                                      rateLimited: fresh?.error?.contains("429") == true)
            nextAllowed = Date().addingTimeInterval(delay)
            guard let fresh else {
                lock.holding { last = nil }
                return
            }
            lock.holding {
                last = profile.source == "statusline"
                    ? fresh
                    : UsageFetcher.keepLastGood(
                        old: last ?? ProviderUsage(),
                        new: fresh,
                        preservePlanOnLive: false,
                        preservePlanOnFallback: true,
                        credentialBound: binding != nil
                    )
            }
            if let binding { cache?.cacheUsage(provider: binding, usage: fresh) }
        }
    }

    private var unavailable: ProviderUsage {
        ProviderUsage(error: tr("账号数据不可用", "Account data unavailable"))
    }

    private func read() -> ProviderUsage? {
        if profile.source == "keychain" {
            guard let token = try? ElinkClaudeTokenStore.shared.token() else { return unavailable }
            return authenticated(Data(token.utf8)).fetchClaude(token: token)
        }
        guard let file = profile.file,
              let attrs = try? FileManager.default.attributesOfItem(atPath: file),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? Int, size <= 1_048_576,
              let data = FileManager.default.contents(atPath: file) else { return unavailable }
        if profile.source == "statusline" {
            guard let date = attrs[.modificationDate] as? Date, date <= Date(),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return unavailable
            }
            return statusline(json, date: date)
        }
        let api = authenticated(data)
        switch provider {
        case "claude":
            guard let credential = UsageFetcher.claudeCredential(data), credential.isValid() else {
                return unavailable
            }
            var usage = api.fetchClaude(token: credential.token)
            if usage.quotaOwnerID == nil || credential.quotaOwnerID == nil || usage.quotaOwnerID == credential.quotaOwnerID {
                usage.plan = UsageFetcher.preferredClaudePlan(usage.plan, fallback: credential.plan)
            }
            return usage
        case "codex":
            guard let credentials = try? UsageFetcher.codexCredentials(fileData: data).get() else {
                return unavailable
            }
            return api.fetchCodex(credentials: credentials)
        default:
            return api.fetchGeminiFromAPI(useEnvironment: false)
        }
    }

    private func authenticated(_ data: Data) -> UsageFetcher {
        // A login file can be replaced even under the same alias. A private, one-way
        // cache key changes on replacement; raw credentials never enter SQLite or the wire.
        let scope = [provider, profile.id, profile.source, profile.file ?? ""].joined(separator: "\0")
        let key = "account:" + ClusterCrypto.sha256(Data(scope.utf8) + data).base64EncodedString()
        if binding == key, let client { return client }
        var cached = cache?.cachedUsage(provider: key) ?? ProviderUsage()
        if provider == "gemini", profile.source == "oauth", cached.primaryIsFiveHour == nil {
            cached.primaryIsFiveHour = false
        }
        lock.holding { last = cached }
        binding = key
        let gemini = provider == "gemini" ? UsageFetcher.geminiCredentials(fileData: data) : nil
        // A response cookie from another profile must not accompany the next bearer token.
        let api = UsageFetcher(geminiCredentialsProvider: { gemini }, requestHandler: { [request] input in
            var isolated = input
            isolated.httpShouldHandleCookies = false
            return request(isolated)
        })
        client = api
        return api
    }

    private func statusline(_ json: [String: Any], date: Date) -> ProviderUsage {
        // This file is already a persistent cache. Never backfill a switched account's
        // partial buckets (or a renamed file) from the previous observation.
        let age = Date().timeIntervalSince(date)
        var usage: ProviderUsage
        if provider == "claude" {
            guard let value = UsageFetcher.claudeStatuslineUsage(json, fetchedAt: date) else {
                return unavailable
            }
            usage = value
        } else {
            usage = UsageFetcher.antigravityCLIUsage(json, fetchedAt: date)
                ?? UsageFetcher.antigravityStatuslineGeminiUsage(json, fetchedAt: date)
        }
        guard usage.primary.percent != nil || usage.weekly.percent != nil || !usage.scopedLimits.isEmpty,
              age <= 6 * 3600 || usage.primary.resetAt != nil || usage.weekly.resetAt != nil
        else { return unavailable }
        usage.isCached = age > UsageFetcher.antigravityCacheFreshness
        return usage
    }
}
