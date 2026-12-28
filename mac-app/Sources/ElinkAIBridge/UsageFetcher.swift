import CoreFoundation
import CryptoKit
import Foundation

final class UsageFetcher {
    /// 本机 CLI 的账号信息独立于额度快照，不能用于跨设备合并。
    struct LocalAccounts {
        var claude: String?
        var antigravity: String?
    }

    private var storedLocalAccounts = LocalAccounts()
    var localAccounts: LocalAccounts { lock.holding { storedLocalAccounts } }

    private let lock = NSLock()
    private let cacheStore: UsageStore?
    private var storedClaude = ProviderUsage()
    private var storedCodex = ProviderUsage()
    private var storedGrok: ProviderUsage?
    /// 只在串行的刷新任务里读写。
    /// 按签发方分开记，一份登录被限流不影响另一份。
    private var nextGrokAllowed: [Bool: Date] = [:]
    /// nil 表示不读 Grok。只有 App 本身传真实目录，测试不会碰到本机登录信息。
    let grokHome: URL?
    private var storedAntigravity: ProviderUsage?
    private var antigravityLogin: AntigravityLogin?
    private var observedAntigravityLoginEmail: String?
    private var lastVerifiedAntigravityEmail: String?
    private var storedAntigravityPlan: (ownerID: String, plan: String, observedAt: Date)?
    private var antigravityRetryWorkItem: DispatchWorkItem?
    private var antigravityQuickRetryScheduled = false
    private var antigravityRetryGeneration: UInt64 = 0
    private var storedGeminiCLI = ProviderUsage()
    private var geminiAccessTokenCache: (identity: String, token: String, expiresAt: Date)?
    private var geminiCodeAssistCache: (identity: String, fromEnvironment: Bool, projectID: String?, plan: String?, fetchedAt: Date)?
    private var geminiCodeAssistBlockedUntil: [String: Date] = [:]
    private static let geminiCodeAssistTTL: TimeInterval = 3600
    private var fetching = false
    private var pendingForcedRefresh = false
    private let pollTime: () -> Date
    private var nextAllowed = Date.distantPast
    private var nextGeminiCLIAllowed = Date.distantPast
    private var lastLogSummary = ""
    private var timer: Timer?
    private var refreshCompletions: [() -> Void] = []
    /// 串行刷新时分别取出并清空 Claude/Codex 和 Gemini CLI 的最长等待时间。
    private var pendingRetryAfter: TimeInterval?
    private let claudeCredentialProvider: () -> Result<ClaudeCredential, CredentialError>
    /// 入参是「这轮刷新是否由用户主动触发」，返回是否观察到凭据续上。
    private let codexCredentialsProvider: () -> Result<(token: String, account: String?), CredentialError>
    private let claudeRefresher: (Bool) -> Bool
    private let geminiCredentialsProvider: () -> Result<GeminiCredentials, CredentialError>?
    private let claudeConfigProvider: () -> Data?
    private let claudeStatuslinePath: String
    private let antigravityStatuslineFilePath: String
    private let antigravityUsageProvider: (() -> Data?)?
    private let antigravityLoginProvider: (() -> Data?)?
    private let antigravityRetryDelay: TimeInterval
    private let requestHandler: (URLRequest) -> HTTPOutcome?
    private let accountPollers: [String: [AccountPoller]]
    let accountsInvalid: Bool
    var onUpdate: (() -> Void)?

    var claude: ProviderUsage { lock.holding { Self.discardingExpiredWindows(storedClaude) } }
    var codex: ProviderUsage { lock.holding { Self.discardingExpiredWindows(storedCodex) } }
    var gemini: ProviderUsage { geminiUsages.first ?? ProviderUsage() }
    /// nil 表示本机没有登录 Grok。
    var grok: ProviderUsage? { lock.holding { storedGrok.map { Self.discardingExpiredWindows($0) } } }

    var geminiUsages: [ProviderUsage] {
        // statusLine 可在两次轮询之间更新，只替换 Antigravity 的整份快照。
        let now = pollTime()
        let last = lock.holding { storedAntigravity?.fetchedAt }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: antigravityStatuslineFilePath),
           let modified = attrs[.modificationDate] as? Date,
           modified <= now,
           now.timeIntervalSince(modified) <= Self.antigravityCacheFreshness,
           last.map({ modified > $0 }) ?? true,
           let cached = Self.cachedAntigravityGeminiUsage(path: antigravityStatuslineFilePath, now: now),
           cached.fresh {
            let filePlan = UsagePlan.normalize(cached.usage.plan)
            var updated = cached.usage
            let persistedRecord: (plan: String, observedAt: Date)? = {
                guard let owner = updated.quotaOwnerID else { return nil }
                return cacheStore?.cachedAccountPlanRecord(ownerID: owner, now: now)
            }()
            var acceptedFilePlan: (owner: String, plan: String, observedAt: Date)?
            lock.holding {
                // 首次检查登录前不发布缓存里的账号。轮询之后也要检查新写入的文件。
                guard updated.quotaOwnerID != nil || storedAntigravity?.quotaOwnerID == nil,
                      antigravityLogin?.accepts(updated, fresh: true) ?? (updated.quotaOwnerID == nil),
                      !(antigravityLogin?.isCompletelyUnknown == true
                        && storedAntigravity?.quotaOwnerID != nil
                        && updated.quotaOwnerID != storedAntigravity?.quotaOwnerID),
                      storedAntigravity?.fetchedAt.map({ modified > $0 }) ?? true else { return }
                if let owner = updated.quotaOwnerID {
                    if let verified = lastVerifiedAntigravityEmail,
                       owner != QuotaIdentity.antigravity(email: verified) {
                        lastVerifiedAntigravityEmail = nil
                        observedAntigravityLoginEmail = nil
                        storedAntigravityPlan = nil
                    }
                    let fileCandidate: (plan: String, observedAt: Date)? = {
                        guard let plan = filePlan else { return nil }
                        let observedAt = updated.fetchedAt ?? modified
                        guard observedAt <= now.addingTimeInterval(60),
                              now.timeIntervalSince(observedAt) <= UsageStore.accountPlanMaxAge else {
                            return nil
                        }
                        acceptedFilePlan = (owner, plan, observedAt)
                        return (plan, observedAt)
                    }()
                    let inMemoryCandidate: (plan: String, observedAt: Date)? = {
                        guard let mem = storedAntigravityPlan,
                              mem.ownerID == owner,
                              mem.observedAt <= now.addingTimeInterval(60),
                              now.timeIntervalSince(mem.observedAt) <= UsageStore.accountPlanMaxAge else {
                            return nil
                        }
                        return (mem.plan, mem.observedAt)
                    }()
                    if let best = Self.newestPlan([fileCandidate, persistedRecord, inMemoryCandidate]) {
                        updated.plan = best.plan
                        storedAntigravityPlan = (owner, best.plan, best.observedAt)
                    } else {
                        updated.plan = nil
                        if storedAntigravityPlan?.ownerID == owner {
                            storedAntigravityPlan = nil
                        }
                    }
                }
                storedAntigravity = updated
                storedLocalAccounts.antigravity = nil
            }
            if let acceptedFilePlan {
                cacheStore?.cacheAccountPlan(
                    ownerID: acceptedFilePlan.owner,
                    plan: acceptedFilePlan.plan,
                    observedAt: acceptedFilePlan.observedAt
                )
            }
        }
        let (agy, cli, loginUnknown) = lock.holding { () -> (ProviderUsage?, ProviderUsage, Bool) in
            if antigravityLogin?.signedOut == true {
                return (nil, storedGeminiCLI, false)
            }
            if antigravityLogin?.email == nil, lastVerifiedAntigravityEmail == nil,
               let usage = storedAntigravity, usage.quotaOwnerID != nil,
               let date = usage.fetchedAt, now.timeIntervalSince(date) > Self.antigravityCacheFreshness {
                return (nil, storedGeminiCLI, false)
            }
            guard var usage = storedAntigravity else {
                return (nil, storedGeminiCLI, false)
            }
            if let owner = usage.quotaOwnerID, usage.plan != nil {
                if let mem = storedAntigravityPlan,
                   mem.ownerID == owner,
                   mem.observedAt <= now.addingTimeInterval(60),
                   now.timeIntervalSince(mem.observedAt) <= UsageStore.accountPlanMaxAge {
                    usage.plan = mem.plan
                } else {
                    usage.plan = nil
                    if storedAntigravityPlan?.ownerID == owner {
                        storedAntigravityPlan = nil
                    }
                }
            }
            return (usage, storedGeminiCLI, antigravityLogin?.isCompletelyUnknown == true)
        }
        let live = Self.discardingExpiredWindows(cli, now: now)
        guard let agy else { return [live] }
        let primary = (agy.isCached || loginUnknown)
            ? Self.discardingExpiredAntigravityWindows(agy, now: now)
            : Self.discardingExpiredWindows(agy, now: now)
        if (primary.isCached || loginUnknown), !primary.hasWindows {
            return [live]
        }
        if live.quotaOwnerID != nil { return [primary, live] }
        if primary.isCached, primary.quotaOwnerID == nil {
            return [Self.mergeGeminiFallback(live: live, stale: primary)]
        }
        // 没有 Google sub 时，实时 CLI 额度仍可独立显示，不能归给旧缓存的账号。
        if primary.isCached, live.hasWindows, let date = primary.fetchedAt,
           now.timeIntervalSince(date) > Self.antigravityCacheFreshness {
            return [live, primary]
        }
        return [primary]
    }

    func accounts(for provider: String) -> [QuotaAccount]? {
        accountPollers[provider]?.compactMap { $0.snapshot }
    }

    func localEmailHints(protect: (String) -> String) -> [String: [String: String]] {
        let state = lock.holding { () -> (invalid: Bool, explicitClaude: Bool, explicitGemini: Bool, agyEmails: [String?]) in
            (
                accountsInvalid,
                accountPollers["claude"] != nil,
                accountPollers["gemini"] != nil,
                [observedAntigravityLoginEmail, storedLocalAccounts.antigravity, storedAntigravity?.accountEmail]
            )
        }
        guard !state.invalid else { return [:] }
        var hints: [String: [String: String]] = [:]
        if !state.explicitGemini {
            var geminiHints: [String: String] = [:]
            for email in state.agyEmails.compactMap({ $0.flatMap(AccountCrypto.normalizedEmail) }) {
                if let owner = QuotaIdentity.antigravity(email: email) {
                    geminiHints[protect(owner)] = email
                }
            }
            if !geminiHints.isEmpty { hints["gemini"] = geminiHints }
        }
        if !state.explicitClaude,
           let account = Self.claudeConfigAccount(claudeConfigProvider()),
           let email = (account["emailAddress"] as? String).flatMap(AccountCrypto.normalizedEmail),
           let owner = QuotaIdentity.account("claude-oauth", parts: [
               account["accountUuid"] as? String,
               account["organizationUuid"] as? String,
           ]) {
            hints["claude"] = [protect(owner): email]
        }
        return hints
    }

    init(cacheStore: UsageStore? = nil,
         accounts: QuotaConfiguration = QuotaConfiguration(),
         claudeTokenProvider: (() -> Result<String, CredentialError>)? = nil,
         claudeCredentialProvider: (() -> Result<ClaudeCredential, CredentialError>)? = nil,
         codexCredentialsProvider: (() -> Result<(token: String, account: String?), CredentialError>)? = nil,
         claudeRefresher: ((Bool) -> Bool)? = nil,
         claudeConfigProvider: (() -> Data?)? = nil,
         claudeStatuslinePath: String = ("~/.cache/statusline/last.json" as NSString).expandingTildeInPath,
         geminiCredentialsProvider: (() -> Result<GeminiCredentials, CredentialError>?)? = nil,
         antigravityStatuslinePath: String = UsageFetcher.antigravityStatuslinePath,
         antigravityUsageProvider: (() -> Data?)? = nil,
         antigravityLoginProvider: (() -> Data?)? = nil,
         antigravityRetryDelay: TimeInterval = 15,
         grokHome: URL? = nil,
         pollTime: @escaping () -> Date = Date.init,
         requestHandler: ((URLRequest) -> HTTPOutcome?)? = nil) {
        self.pollTime = pollTime
        self.cacheStore = cacheStore
        accountsInvalid = accounts.invalid
        var pollers: [String: [AccountPoller]] = [:]
        for (provider, profiles) in accounts.profiles {
            pollers[provider] = profiles.map {
                AccountPoller(provider: provider, profile: $0, cache: cacheStore,
                              request: requestHandler ?? Self.request)
            }
        }
        self.accountPollers = pollers
        if let claudeCredentialProvider {
            self.claudeCredentialProvider = claudeCredentialProvider
        } else if let claudeTokenProvider {
            self.claudeCredentialProvider = { claudeTokenProvider().map { ClaudeCredential(token: $0, expiresAt: nil) } }
        } else {
            self.claudeCredentialProvider = Self.defaultClaudeCredential
        }
        self.codexCredentialsProvider = codexCredentialsProvider ?? Self.codexCredentials
        self.claudeRefresher = claudeRefresher ?? { userInitiated in
            ClaudeDelegatedRefresh.attempt(
                userInitiated: userInitiated,
                credentialIsUsable: { Self.claudeKeychainCredentialIsValid() }
            )
        }
        self.claudeConfigProvider = claudeConfigProvider ?? {
            FileManager.default.contents(atPath: ("~/.claude.json" as NSString).expandingTildeInPath)
        }
        self.claudeStatuslinePath = claudeStatuslinePath
        self.geminiCredentialsProvider = geminiCredentialsProvider ?? Self.defaultGeminiCredentialsFromDisk
        self.antigravityStatuslineFilePath = antigravityStatuslinePath
        self.antigravityUsageProvider = antigravityUsageProvider
        self.antigravityLoginProvider = antigravityLoginProvider
        self.antigravityRetryDelay = antigravityRetryDelay
        self.grokHome = grokHome
        self.requestHandler = requestHandler ?? Self.request
        // Never load legacy provider-only rows into an unknown login. Codex
        // has a local file; Claude (Keychain) and Gemini (project lookup)
        // must wait for the background refresh to establish their scope.
        if !accountsInvalid, cacheStore != nil, pollers["codex"] == nil,
           case let .success(credentials) = self.codexCredentialsProvider() {
            let restored = automaticCodexUsage(ProviderUsage(), credentials: credentials)
            if restored.isCached { storedCodex = restored }
        }
    }

    deinit {
        timer?.invalidate()
        lock.holding {
            antigravityRetryWorkItem?.cancel()
            antigravityRetryWorkItem = nil
        }
    }

    /// The local owner includes the workspace, organization or project.
    /// Never store raw credentials or a stable, publicly guessable account ID.
    private static func automaticCacheID(source: String, credential: String, localOwner: String) -> String {
        let key = SymmetricKey(data: Data(credential.utf8))
        let scope = Data("automatic-quota-v1\0\(source)\0\(localOwner)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: scope, using: key)
        return "automatic:" + Data(mac).base64EncodedString()
    }

    private func automaticUsage(_ usage: ProviderUsage, source: String, credential: String,
                                localOwner: String?, requestScope: String? = nil) -> ProviderUsage {
        // An opaque token can access several workspaces. Even without a
        // publishable owner, keepLastGood must distinguish those requests.
        let binding = requestScope.map { credential + "\0" + $0 } ?? credential
        var value = QuotaIdentity.bound(usage, source: source, binding: binding,
                                        ownerID: usage.quotaOwnerID ?? localOwner)
        guard let cacheStore, !credential.isEmpty, let localOwner,
              value.quotaOwnerID == localOwner else { return value }
        let cacheID = Self.automaticCacheID(source: source, credential: credential, localOwner: localOwner)
        if value.hasWindows {
            cacheStore.cacheUsage(provider: cacheID, usage: value)
        } else if let cached = cacheStore.cachedUsage(provider: cacheID) {
            value.primary = cached.primary
            value.weekly = cached.weekly
            value.fetchedAt = cached.fetchedAt
            value.isCached = true
            if value.plan == nil { value.plan = cached.plan }
            if value.primaryIsFiveHour == nil {
                value.primaryIsFiveHour = cached.primaryIsFiveHour ?? (source == "gemini-code-assist" ? false : nil)
            }
        }
        return value
    }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func refresh(force: Bool = false, completion: (() -> Void)? = nil) {
        guard !accountsInvalid else {
            DispatchQueue.main.async { self.onUpdate?(); completion?() }
            return
        }
        guard !accountPollers.isEmpty else {
            refreshAutomatic(force: force, completion: completion)
            return
        }
        // Each named account has a serial lane and its own Retry-After budget.
        // Even if automatic discovery is backing off, the other accounts still poll.
        let group = DispatchGroup()
        for account in accountPollers.values.joined() { account.poll(force: force, group: group) }
        group.enter()
        refreshAutomatic(force: force) { group.leave() }
        group.notify(queue: .main) { [weak self] in
            self?.onUpdate?()
            completion?()
        }
    }

    private func refreshAutomatic(force: Bool, completion: (() -> Void)?) {
        var completeWithoutRefresh = false
        let shouldStart = lock.holding { () -> Bool in
            if fetching {
                if let completion { refreshCompletions.append(completion) }
                if force { pendingForcedRefresh = true }
                return false
            }
            guard force || pollTime() >= nextAllowed else {
                completeWithoutRefresh = completion != nil
                return false
            }
            if let completion { refreshCompletions.append(completion) }
            fetching = true
            return true
        }
        if completeWithoutRefresh {
            DispatchQueue.main.async { completion?() }
        }
        guard shouldStart else { return }
        performRefresh(force: force)
    }

    /// `force` 在请求进行中到达时不能只挂一个 completion：那一轮已经捕获了旧
    /// 凭据。保持 fetching=true 串行补跑一轮，直到最后一次强制刷新之后再完成
    /// 所有等待者，避免旧 token 的 401/429 冒充新 token 的结果。
    private func performRefresh(force: Bool = false) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let refreshGeneration: UInt64 = self.lock.holding {
                self.antigravityRetryGeneration &+= 1
                self.antigravityRetryWorkItem?.cancel()
                self.antigravityRetryWorkItem = nil
                if force { self.antigravityQuickRetryScheduled = false }
                return self.antigravityRetryGeneration
            }
            let claude = self.accountPollers["claude"] == nil ? self.fetchClaude(userInitiated: force) : ProviderUsage()
            let codex = self.accountPollers["codex"] == nil ? self.fetchCodex() : ProviderUsage()
            let retryAfter = self.takeRetryAfter()
            let grok = self.fetchGrok(force: force)
            var local = LocalAccounts()
            let automaticGemini = self.accountPollers["gemini"] == nil
            let observation = automaticGemini ? self.fetchAntigravity(expectedGeneration: refreshGeneration) : nil
            let agy = observation?.usage
            // CLI 退避期间保留上一份快照，Antigravity 仍按正常周期更新。
            let pollCLI = automaticGemini && (force || self.pollTime() >= self.nextGeminiCLIAllowed)
            let cli = pollCLI ? (self.fetchGeminiFromAPI() ?? ProviderUsage()) : nil
            if self.accountPollers["claude"] == nil, claude.quotaOwnerID == nil,
               let email = Self.claudeConfigAccount(self.claudeConfigProvider())?["emailAddress"] as? String {
                local.claude = AccountCrypto.normalizedEmail(email)
            }
            let result = self.lock.holding { () -> (completions: [() -> Void], refreshAgain: Bool, retryWorkItem: DispatchWorkItem?) in
                self.storedClaude = Self.keepLastGood(old: self.storedClaude, new: claude)
                self.storedCodex = Self.keepLastGood(old: self.storedCodex, new: codex)
                self.storedGrok = grok
                if let observation {
                    if self.antigravityRetryGeneration == refreshGeneration {
                        self.applyAntigravityObservationLocked(observation, localAccounts: &local)
                    }
                } else {
                    self.antigravityLogin = nil
                    self.observedAntigravityLoginEmail = nil
                    self.lastVerifiedAntigravityEmail = nil
                    self.storedAntigravityPlan = nil
                    self.storedAntigravity = nil
                }
                self.storedLocalAccounts = local
                let now = self.pollTime()
                if let cli {
                    self.storedGeminiCLI = Self.keepLastGood(
                        old: self.storedGeminiCLI,
                        new: cli,
                        preservePlanOnLive: false,
                        preservePlanOnFallback: true
                    )
                    let delay = Self.backoffInterval(retryAfter: self.takeRetryAfter(),
                                                     rateLimited: cli.error?.contains("429") == true)
                    self.nextGeminiCLIAllowed = now.addingTimeInterval(delay)
                }
                let rateLimited = claude.error?.contains("429") == true
                    || codex.error?.contains("429") == true
                self.nextAllowed = now.addingTimeInterval(
                    Self.backoffInterval(retryAfter: retryAfter, rateLimited: rateLimited))
                let summary = "usage claude=\(Self.describe(claude)) codex=\(Self.describe(codex))"
                    + " agy=\(agy.map(Self.describe) ?? "n/a") gemini=\(cli.map(Self.describe) ?? "n/a")"
                if summary != self.lastLogSummary {
                    self.lastLogSummary = summary
                    if claude.error != nil || codex.error != nil || cli?.error != nil {
                        Log.warning(summary, category: "usage")
                    } else {
                        Log.info(summary, category: "usage")
                    }
                }
                if self.pendingForcedRefresh {
                    self.pendingForcedRefresh = false
                    return ([], true, nil)
                }
                let retryWorkItem: DispatchWorkItem?
                if automaticGemini, self.antigravityRetryGeneration == refreshGeneration {
                    retryWorkItem = self.prepareAntigravityQuickRetryLocked(observation?.needsQuickRetry == true)
                } else {
                    retryWorkItem = nil
                }
                self.fetching = false
                let values = self.refreshCompletions
                self.refreshCompletions.removeAll()
                return (values, false, retryWorkItem)
            }
            if let retryWorkItem = result.retryWorkItem {
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + max(0, self.antigravityRetryDelay),
                    execute: retryWorkItem
                )
            }
            DispatchQueue.main.async {
                if self.accountPollers.isEmpty { self.onUpdate?() }
                if result.refreshAgain {
                    // 补跑的这一轮就是那次强制刷新本身。
                    self.performRefresh(force: true)
                } else {
                    result.completions.forEach { $0() }
                }
            }
        }
    }

    private func applyAntigravityObservationLocked(
        _ observation: AntigravityObservation,
        localAccounts: inout LocalAccounts
    ) {
        let login = observation.login
        antigravityLogin = login
        if login.signedOut {
            observedAntigravityLoginEmail = nil
            lastVerifiedAntigravityEmail = nil
            storedAntigravityPlan = nil
        } else if let confirmedEmail = observation.confirmedEmail {
            observedAntigravityLoginEmail = confirmedEmail
            lastVerifiedAntigravityEmail = confirmedEmail
        } else if login.isCompletelyUnknown {
            if let usageOwner = observation.usage?.quotaOwnerID,
               let verified = lastVerifiedAntigravityEmail,
               usageOwner != QuotaIdentity.antigravity(email: verified) {
                lastVerifiedAntigravityEmail = nil
                observedAntigravityLoginEmail = nil
                storedAntigravityPlan = nil
            } else {
                observedAntigravityLoginEmail = lastVerifiedAntigravityEmail
            }
        } else {
            observedAntigravityLoginEmail = login.email
            lastVerifiedAntigravityEmail = nil
        }

        if let resolvedPlan = observation.resolvedPlan {
            if let existing = storedAntigravityPlan,
               existing.ownerID == resolvedPlan.ownerID,
               existing.observedAt > resolvedPlan.observedAt {
                // Keep fresher in-memory plan record.
            } else {
                storedAntigravityPlan = resolvedPlan
            }
        } else if let owner = observation.usage?.quotaOwnerID,
                  storedAntigravityPlan?.ownerID == owner {
            storedAntigravityPlan = nil
        }

        if observation.preservedExisting {
            storedAntigravity = observation.usage
        } else {
            storedAntigravity = observation.usage.map {
                Self.keepLastGood(
                    old: storedAntigravity ?? ProviderUsage(),
                    new: $0,
                    preservePlanOnLive: false,
                    preservePlanOnFallback: false
                )
            }
        }
        localAccounts.antigravity = observation.usage?.quotaOwnerID == nil ? login.email : nil
    }

    private func prepareAntigravityQuickRetryLocked(_ needsQuickRetry: Bool) -> DispatchWorkItem? {
        guard needsQuickRetry else {
            antigravityQuickRetryScheduled = false
            antigravityRetryWorkItem?.cancel()
            antigravityRetryWorkItem = nil
            return nil
        }
        guard !antigravityQuickRetryScheduled, accountPollers["gemini"] == nil else {
            return nil
        }
        antigravityQuickRetryScheduled = true
        antigravityRetryWorkItem?.cancel()
        antigravityRetryGeneration &+= 1
        let generation = antigravityRetryGeneration
        let item = DispatchWorkItem { [weak self] in
            self?.performAntigravityQuickRetry(generation: generation)
        }
        antigravityRetryWorkItem = item
        return item
    }

    private func performAntigravityQuickRetry(generation: UInt64) {
        let shouldRun: Bool = lock.holding {
            guard antigravityRetryGeneration == generation,
                  !fetching,
                  accountPollers["gemini"] == nil else {
                return false
            }
            antigravityRetryWorkItem = nil
            return true
        }
        guard shouldRun else { return }

        let observation = fetchAntigravity(expectedGeneration: generation)
        let updated: Bool = lock.holding {
            guard antigravityRetryGeneration == generation else { return false }
            var local = storedLocalAccounts
            applyAntigravityObservationLocked(observation, localAccounts: &local)
            storedLocalAccounts = local
            if !observation.login.isCompletelyUnknown {
                antigravityQuickRetryScheduled = false
            }
            return true
        }
        if updated {
            DispatchQueue.main.async { [weak self] in self?.onUpdate?() }
        }
    }

    static func describe(_ usage: ProviderUsage) -> String {
        var parts: [String] = []
        if let percent = usage.primary.percent {
            parts.append("primary=\(Int(percent))%")
        }
        if let percent = usage.weekly.percent {
            parts.append("weekly=\(Int(percent))%")
        }
        if usage.isCached { parts.append("cached") }
        if let error = usage.error { parts.append("error=\(error)") }
        return parts.isEmpty ? "n/a" : parts.joined(separator: " ")
    }

    static func keepLastGood(
        old: ProviderUsage,
        new: ProviderUsage,
        preservePlanOnLive: Bool = true,
        preservePlanOnFallback: Bool = true,
        credentialBound: Bool = false
    ) -> ProviderUsage {
        let now = Date()
        // A provider is not a cache key. Do not inherit old windows or paid
        // pools when the CLI, credential or verified account changed.
        guard old.quotaSource == new.quotaSource, old.quotaOwnerID == new.quotaOwnerID else {
            return discardingExpiredWindows(new, now: now)
        }
        let hasIdentityOrBinding = old.quotaOwnerID != nil || old.quotaSource?.contains(":") == true
        let canInheritPlanOnFallback = preservePlanOnFallback && (credentialBound || hasIdentityOrBinding)
        let canInheritPlanOnLive = preservePlanOnLive && hasIdentityOrBinding
        var current = new
        // statusline 缓存里没有额外用量和作用域限额，它落地时不该把上一轮真正
        // 取到的那份抹掉——卡片此时已经标了「缓存」，整块消失只会让人以为
        // 额度池被关了。
        if current.isCached {
            if current.extraUsage == nil { current.extraUsage = old.extraUsage }
            if current.creditBalance == nil { current.creditBalance = old.creditBalance }
            if current.scopedLimits.isEmpty { current.scopedLimits = old.scopedLimits }
            if canInheritPlanOnFallback, current.plan == nil { current.plan = old.plan }
            if current.primaryIsFiveHour == nil { current.primaryIsFiveHour = old.primaryIsFiveHour }
        }
        current.primary = current.primary.discardingIfExpired(at: now)
        current.weekly = current.weekly.discardingIfExpired(at: now)
        let previousPrimary = old.primary.discardingIfExpired(at: now)
        let previousWeekly = old.weekly.discardingIfExpired(at: now)
        let hadGoodValue = previousPrimary.percent != nil || previousWeekly.percent != nil
        // 请求失败回退到 statusline 缓存时，不能让更旧的缓存覆盖内存里更新鲜的配额
        if current.isCached, hadGoodValue,
           let newFetched = current.fetchedAt, let oldFetched = old.fetchedAt,
           oldFetched > newFetched {
            var retained = old
            retained.primary = previousPrimary
            retained.weekly = previousWeekly
            retained.error = new.error
            retained.isCached = true
            if !canInheritPlanOnFallback { retained.plan = current.plan }
            return retained
        }
        guard current.primary.percent == nil, current.weekly.percent == nil, hadGoodValue else {
            if canInheritPlanOnLive, current.plan == nil { current.plan = old.plan }
            if current.primaryIsFiveHour == nil { current.primaryIsFiveHour = old.primaryIsFiveHour }
            return current
        }
        var retained = old
        retained.primary = previousPrimary
        retained.weekly = previousWeekly
        retained.error = new.error
        retained.isCached = true
        if !canInheritPlanOnFallback { retained.plan = current.plan }
        return retained
    }

    static func discardingExpiredAntigravityWindows(_ usage: ProviderUsage,
                                                    now: Date = Date()) -> ProviderUsage {
        var value = discardingExpiredWindows(usage, now: now)
        if let fetchedAt = value.fetchedAt, now.timeIntervalSince(fetchedAt) > 6 * 3600 {
            if value.primary.resetAt == nil { value.primary = UsageWindow() }
            if value.weekly.resetAt == nil { value.weekly = UsageWindow() }
            value.scopedLimits.removeAll { $0.window.resetAt == nil }
        }
        return value
    }

    static func discardingExpiredWindows(_ usage: ProviderUsage,
                                                  now: Date = Date()) -> ProviderUsage {
        var value = usage
        value.primary = value.primary.discardingIfExpired(at: now)
        value.weekly = value.weekly.discardingIfExpired(at: now)
        value.scopedLimits = value.scopedLimits
            .map { $0.discardingIfExpired(at: now) }
            .filter { $0.window.percent != nil }
        return value
    }

    /// 两家 provider 同轮都被限流时取更长的那个，避免为了迁就一家而顶着
    /// 另一家的窗口重试。
    func takeRetryAfter() -> TimeInterval? {
        defer { pendingRetryAfter = nil }
        return pendingRetryAfter
    }

    private func noteRetryAfter(_ outcome: HTTPOutcome) {
        guard let seconds = outcome.retryAfter else { return }
        pendingRetryAfter = max(pendingRetryAfter ?? 0, seconds)
    }

    /// Claude Code 只在自己发请求时才续期，空闲会话不会：凭据过期时先让它自己
    /// 刷新一次，再重新读。观察不到续上就别白发一次注定 401 的请求——401 之后的
    /// 重试会被限流，429 的退避最长能拖到一小时。
    private func claudeCredentialRenewingIfExpired(
        userInitiated: Bool
    ) -> Result<ClaudeCredential, CredentialError> {
        let result = claudeCredentialProvider()
        guard case let .failure(error) = result,
              error == .expiredClaudeCredentials,
              claudeRefresher(userInitiated) else { return result }
        return claudeCredentialProvider()
    }

    private func fetchClaude(userInitiated: Bool) -> ProviderUsage {
        let credential: ClaudeCredential
        switch claudeCredentialRenewingIfExpired(userInitiated: userInitiated) {
        case let .success(value):
            credential = value
        case let .failure(error):
            return claudeFallback(error: error.localizedDescription)
        }
        var usage = automaticUsage(fetchClaude(token: credential.token), source: "claude-oauth",
                                   credential: credential.token, localOwner: credential.quotaOwnerID)
        let config = claudeConfigProvider()
        if usage.quotaOwnerID != nil {
            usage.accountEmail = Self.claudeEmail(ownerID: usage.quotaOwnerID, config: config)
        }
        let configPlan = Self.claudePlan(ownerID: usage.quotaOwnerID, config: config)
        let credentialPlan = (usage.quotaOwnerID == nil || credential.quotaOwnerID == nil || usage.quotaOwnerID == credential.quotaOwnerID)
            ? credential.plan : nil
        usage.plan = Self.preferredClaudePlan(
            Self.preferredClaudePlan(usage.plan, fallback: configPlan),
            fallback: credentialPlan
        )
        if !usage.hasWindows, let error = usage.error, let cached = cachedClaudeUsage() {
            // The fallback may come from a different shell login. It is a
            // separate observation, not an authenticated substitute.
            var fallback = cached
            fallback.error = error
            return fallback
        }
        return usage
    }

    private static func claudeConfigAccount(_ config: Data?) -> [String: Any]? {
        guard let config, let json = try? JSONSerialization.jsonObject(with: config) as? [String: Any]
        else { return nil }
        return json["oauthAccount"] as? [String: Any]
    }

    /// Claude Code's config can name a different login than the credential, so
    /// its email counts only when the account and organization both match.
    static func claudeEmail(ownerID: String?, config: Data?) -> String? {
        guard let ownerID, let account = claudeConfigAccount(config),
              QuotaIdentity.account("claude-oauth", parts: [account["accountUuid"] as? String,
                                                            account["organizationUuid"] as? String]) == ownerID
        else { return nil }
        return (account["emailAddress"] as? String).flatMap(AccountCrypto.normalizedEmail)
    }

    static func preferredClaudePlan(_ primary: String?, fallback: String?) -> String? {
        if primary == "Max", let fallback, fallback.hasPrefix("Max ") {
            return fallback
        }
        return primary ?? fallback
    }

    static func claudePlan(ownerID: String?, config: Data?) -> String? {
        guard let ownerID, let account = claudeConfigAccount(config),
              QuotaIdentity.account("claude-oauth", parts: [account["accountUuid"] as? String,
                                                            account["organizationUuid"] as? String]) == ownerID
        else { return nil }
        return UsagePlan.normalize(
            account["organizationType"] as? String,
            rateLimitTier: (account["userRateLimitTier"] as? String)
                ?? (account["organizationRateLimitTier"] as? String)
        )
    }

    /// Explicit profiles must not fall back to the global statusline.
    func fetchClaude(token: String) -> ProviderUsage {
        guard let outcome = requestHandler(Self.claudeUsageRequest(token: token)) else {
            return ProviderUsage(error: tr("Claude 用量请求失败", "Claude usage request failed"))
        }
        guard outcome.status == 200 else {
            noteRetryAfter(outcome)
            return ProviderUsage(
                error: tr("Claude 用量 HTTP \(outcome.status)", "Claude usage HTTP \(outcome.status)"))
        }
        guard let json = try? JSONSerialization.jsonObject(with: outcome.data) as? [String: Any] else {
            return ProviderUsage(error: tr("Claude 用量响应解析失败", "Failed to parse Claude usage response"))
        }
        var usage = Self.claudeUsage(json, fetchedAt: Date())
        if let org = json["organization"] as? [String: Any] {
            if usage.plan == nil {
                usage.plan = UsagePlan.normalize(
                    (org["organization_type"] as? String) ?? (org["plan_type"] as? String),
                    rateLimitTier: org["rate_limit_tier"] as? String
                )
            }
            if let account = json["account"] as? [String: Any] {
                usage.quotaOwnerID = QuotaIdentity.account("claude-oauth",
                    parts: [account["uuid"] as? String, org["uuid"] as? String])
            }
        }
        return usage
    }

    /// 用量端点是 Claude Code 的私有接口，只认它自己的那套请求头。
    ///
    /// `anthropic-beta` 之外还要带 claude-code 的 User-Agent：不带等于主动告诉
    /// 服务端「这不是 Claude Code」，而这个端点没有任何理由优待一个陌生客户端。
    static func claudeUsageRequest(token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(claudeCodeUserAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// 取本机装的那份 Claude Code 版本号，取不到就兜一个已知能用的值。
    /// 版本号旧一点无所谓，请求里没有 UA 才是问题。
    static let claudeCodeUserAgent = "claude-code/\(claudeCodeVersion() ?? "2.1.0")"

    static let claudeBinaryCandidates = [
        "~/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
    ]

    /// 原生安装器把可执行文件软链到 `.../versions/<版本号>`，顺着链接找回版本号即可。
    /// 其他安装方式找不到就返回 nil，交给上面的兜底值——为了一个请求头去跑
    /// `claude --version`（每次都要起一个进程）不划算。
    static func claudeCodeVersion(
        candidates: [String] = UsageFetcher.claudeBinaryCandidates,
        resolve: (String) -> String? = { path in
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        }
    ) -> String? {
        for candidate in candidates {
            guard let resolved = resolve((candidate as NSString).expandingTildeInPath) else { continue }
            if let version = URL(fileURLWithPath: resolved).pathComponents
                .reversed().first(where: isVersionComponent) {
                return version
            }
        }
        return nil
    }

    private static func isVersionComponent(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return false }
        return parts.prefix(3).allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    static func claudeUsage(_ json: [String: Any], fetchedAt: Date,
                            now: Date = Date()) -> ProviderUsage {
        ProviderUsage(
            primary: isoWindow(json["five_hour"], now: now),
            weekly: isoWindow(json["seven_day"], now: now),
            scopedLimits: claudeScopedLimits(json, now: now),
            extraUsage: claudeExtraUsage(json["extra_usage"]),
            fetchedAt: fetchedAt
        )
    }

    /// `extra_usage` 的金额是最小货币单位，`decimal_places` 说明缩几位。
    /// 关掉的池子返回 nil：没有额度可用时展示一条「0 / 0」只是噪声。
    static func claudeExtraUsage(_ value: Any?) -> ExtraUsage? {
        guard let object = value as? [String: Any],
              object["is_enabled"] as? Bool == true,
              let used = (object["used_credits"] as? NSNumber)?.doubleValue,
              let limit = (object["monthly_limit"] as? NSNumber)?.doubleValue,
              limit > 0 else { return nil }
        let places = (object["decimal_places"] as? NSNumber)?.intValue ?? 2
        let scale = pow(10.0, Double(min(max(places, 0), 6)))
        let percent = (object["utilization"] as? NSNumber)?.doubleValue ?? used / limit * 100
        let currency = (object["currency"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ExtraUsage(
            used: used / scale,
            limit: limit / scale,
            percent: min(100, max(0, percent)),
            unit: currency.isEmpty ? "USD" : currency
        )
    }

    /// 模型作用域的周限额。新版接口放在 `limits` 数组里（条目带 `scope.model`），
    /// 老账号仍然是平铺的 `seven_day_opus` / `seven_day_sonnet`，两种都读。
    ///
    /// 不按 `is_active` 过滤：实测正在生效的限额也会报 false，拿它当开关会把
    /// 真实限额整条藏掉。
    static func claudeScopedLimits(_ json: [String: Any], now: Date = Date()) -> [ScopedLimit] {
        var result: [ScopedLimit] = []
        var seen: Set<String> = []
        for entry in json["limits"] as? [[String: Any]] ?? [] {
            let group = ((entry["group"] as? String) ?? (entry["kind"] as? String) ?? "").lowercased()
            guard group.contains("weekly"),
                  let model = (entry["scope"] as? [String: Any])?["model"] as? [String: Any] else {
                continue
            }
            let identifier = (model["id"] as? String) ?? ""
            let title = (model["display_name"] as? String) ?? identifier
            guard !title.isEmpty, seen.insert(title.lowercased()).inserted else { continue }
            let resetAt = (entry["resets_at"] as? String).flatMap(isoDate)
            let window = UsageWindow(
                percent: (entry["percent"] as? NSNumber)?.doubleValue,
                resetMinutes: resetAt.flatMap {
                    remainingMinutes(untilEpoch: $0.timeIntervalSince1970, now: now)
                },
                resetAt: resetAt
            ).discardingIfExpired(at: now)
            guard window.percent != nil else { continue }
            result.append(ScopedLimit(id: identifier.isEmpty ? title : identifier,
                                      title: title, window: window))
        }
        for (key, title) in [("seven_day_opus", "Opus"), ("seven_day_sonnet", "Sonnet")] {
            guard seen.insert(title.lowercased()).inserted else { continue }
            let window = isoWindow(json[key], now: now)
            guard window.percent != nil else { continue }
            result.append(ScopedLimit(id: key, title: title, window: window))
        }
        return result
    }

    enum ClaudeTokenValidationError: LocalizedError, Equatable {
        case rejected
        case temporarilyLimited
        case requestFailed
        case invalidResponse
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .rejected:
                return tr("Claude 拒绝了这个 token，请重新运行 claude setup-token",
                          "Claude rejected this token; run claude setup-token again")
            case .temporarilyLimited:
                return tr("Claude 用量接口暂时受限，请稍后重试",
                          "Claude usage is temporarily limited; try again later")
            case .requestFailed:
                return tr("无法连接 Claude 验证 token", "Could not reach Claude to validate the token")
            case .invalidResponse:
                return tr("Claude 验证响应格式无效", "Claude returned an invalid validation response")
            case let .http(status):
                return tr("Claude token 验证 HTTP \(status)", "Claude token validation HTTP \(status)")
            }
        }
    }

    /// 保存前先用候选 token 请求一次用量。只有服务端明确返回成功才允许覆盖
    /// Keychain 里的旧值；网络错误、限流和 401/403 都保留旧凭据。
    @discardableResult
    static func validateClaudeToken(
        _ token: String, session: URLSession = .shared,
        completion: @escaping (Result<ProviderUsage, ClaudeTokenValidationError>) -> Void
    ) -> CancellableOperation {
        let op = CancellableOperation()
        let task = session.dataTask(with: claudeUsageRequest(token: token)) { data, response, _ in
            guard !op.isCancelled else { return }
            let outcome = (response as? HTTPURLResponse).flatMap { response in
                data.map { HTTPOutcome(data: $0, status: response.statusCode, retryAfter: nil) }
            }
            let result = claudeTokenValidation(outcome: outcome)
            DispatchQueue.main.async { if !op.isCancelled { completion(result) } }
        }
        op.addCleanup { [weak task] in task?.cancel() }
        task.resume()
        return op
    }

    static func claudeTokenValidation(
        outcome: HTTPOutcome?, now: Date = Date()
    ) -> Result<ProviderUsage, ClaudeTokenValidationError> {
        guard let outcome else { return .failure(.requestFailed) }
        if outcome.status == 401 || outcome.status == 403 { return .failure(.rejected) }
        if outcome.status == 429 { return .failure(.temporarilyLimited) }
        guard outcome.status == 200 else { return .failure(.http(outcome.status)) }
        guard let json = try? JSONSerialization.jsonObject(with: outcome.data) as? [String: Any] else {
            return .failure(.invalidResponse)
        }
        return .success(claudeUsage(json, fetchedAt: now, now: now))
    }

    func acceptValidatedClaudeUsage(_ usage: ProviderUsage) {
        if accountPollers["claude"] != nil {
            // Reread only the configured sources; never relabel this token as the first account.
            refresh(force: true)
            return
        }
        cacheStore?.cacheUsage(provider: "claude", usage: usage)
        lock.holding {
            storedClaude = usage
            storedLocalAccounts.claude = nil
            // 验证请求与周期刷新可能并发。旧凭据请求若仍在飞行，必须在它落地后
            // 再补一轮新凭据请求，否则旧 401/429 会覆盖刚验证成功的状态。
            if fetching { pendingForcedRefresh = true }
        }
        if Thread.isMainThread {
            onUpdate?()
        } else {
            DispatchQueue.main.async { [weak self] in self?.onUpdate?() }
        }
    }

    private func claudeFallback(error: String) -> ProviderUsage {
        guard var cached = cachedClaudeUsage() else {
            return QuotaIdentity.bound(ProviderUsage(error: error), source: "claude-unavailable")
        }
        cached.error = error
        return cached
    }

    private func cachedClaudeUsage(now: Date = Date()) -> ProviderUsage? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: claudeStatuslinePath),
              let modified = attributes[.modificationDate] as? Date,
              now.timeIntervalSince(modified) >= 0,
              let data = FileManager.default.contents(atPath: claudeStatuslinePath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard var usage = Self.claudeStatuslineUsage(json, fetchedAt: modified, now: now) else { return nil }
        let hasResetTime = usage.primary.resetAt != nil || usage.weekly.resetAt != nil
        guard hasResetTime || now.timeIntervalSince(modified) <= 6 * 60 * 60 else { return nil }
        usage.isCached = true
        return QuotaIdentity.bound(usage, source: "claude-statusline")
    }

    static func claudeStatuslineUsage(_ json: [String: Any], fetchedAt: Date,
                                      now: Date = Date()) -> ProviderUsage? {
        guard let limits = json["rate_limits"] as? [String: Any] else { return nil }
        let primary = statuslineWindow(limits["five_hour"], now: now)
        let weekly = statuslineWindow(limits["seven_day"], now: now)
        guard primary.percent != nil || weekly.percent != nil else { return nil }
        return ProviderUsage(primary: primary, weekly: weekly, fetchedAt: fetchedAt, isCached: true)
    }

    private static func statuslineWindow(_ value: Any?, now: Date) -> UsageWindow {
        guard let object = value as? [String: Any] else { return UsageWindow() }
        let percent = (object["used_percentage"] as? NSNumber)?.doubleValue
        let resetAt = (object["resets_at"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue)
        }
        return UsageWindow(
            percent: percent,
            resetMinutes: resetAt.flatMap {
                Self.remainingMinutes(untilEpoch: $0.timeIntervalSince1970, now: now)
            },
            resetAt: resetAt
        ).discardingIfExpired(at: now)
    }

    /// 窗口已过期（resets_at <= now）时返回 nil，显示端渲染为 "—"。
    private static func remainingMinutes(untilEpoch epoch: Double, now: Date = Date()) -> Int? {
        let seconds = epoch - now.timeIntervalSince1970
        return seconds > 0 ? Int(seconds / 60) : nil
    }

    private func fetchGrok(force: Bool) -> ProviderUsage? {
        guard let grokHome else { return nil }
        let logins = GrokUsage.logins(in: grokHome)
        return logins.first.map { fetchGrok($0, fallback: logins.dropFirst().first, home: grokHome, force: force) }
    }

    private func fetchGrok(_ login: GrokUsage.Login, fallback: GrokUsage.Login?, home: URL, force: Bool) -> ProviderUsage {
        // 两家的用户 ID 各自编号，不能混为同一个账号；日志里只有 xAI 的额度
        let owner = QuotaIdentity.account(login.isCursor ? "grok-cursor" : "grok", parts: [login.userID])
        let logged = login.isCursor ? nil : GrokUsage.lastLogged(in: home, userID: login.userID)
        let old = grok.flatMap { owner != nil && $0.quotaOwnerID == owner ? $0 : nil }
        let signedIn = login.isValid
        var live: ProviderUsage?
        var email = login.email.flatMap(AccountCrypto.normalizedEmail) ?? old?.accountEmail
        var error = tr("Grok 登录已过期，请在终端运行 grok login", "Grok sign-in expired. Run grok login in Terminal")
        if signedIn, !force, pollTime() < nextGrokAllowed[login.isCursor] ?? .distantPast {
            error = tr("Grok 用量 HTTP 429，稍后自动重试", "Grok usage HTTP 429 — will retry automatically")
        } else if signedIn {
            let outcome = requestHandler(login.isCursor
                ? GrokUsage.cursorRequest("GetCurrentPeriodUsage", token: login.token)
                : GrokUsage.request(token: login.token))
            // 本地看着没过期、但已被服务端拒绝时，换另一份登录；那边也没有额度就留着这边的缓存
            if outcome?.status == 401, let fallback, fallback.isValid {
                let other = fetchGrok(fallback, fallback: nil, home: home, force: force)
                if other.hasWindows { return other }
                error = other.error ?? error
            }
            if let outcome, (200...299).contains(outcome.status) {
                nextGrokAllowed[login.isCursor] = nil
                let json = try? JSONSerialization.jsonObject(with: outcome.data) as? [String: Any]
                if login.isCursor {
                    live = json.flatMap { GrokUsage.cursorQuota($0, fetchedAt: Date()) }
                    let info = cursorObject("GetPlanInfo", token: login.token)?["planInfo"] as? [String: Any]
                    live?.plan = UsagePlan.normalize(info?["planName"] as? String)
                    if email == nil, nextGrokAllowed[true] == nil {
                        email = (cursorObject("GetMe", token: login.token)?["email"] as? String).flatMap(AccountCrypto.normalizedEmail)
                    }
                } else {
                    live = (json?["config"] as? [String: Any]).flatMap { GrokUsage.quota($0, fetchedAt: Date()) }
                }
                error = tr("Grok 用量响应解析失败", "Failed to parse Grok usage response")
            } else if let outcome, outcome.status == 429 {
                holdGrok(isCursor: login.isCursor, outcome)
                error = tr("Grok 用量 HTTP 429，稍后自动重试", "Grok usage HTTP 429 — will retry automatically")
            } else if let outcome, outcome.status != 401 {
                error = tr("Grok 用量 HTTP \(outcome.status)", "Grok usage HTTP \(outcome.status)")
            } else if outcome == nil {
                error = tr("Grok 用量请求失败", "Grok usage request failed")
            }
        }
        var result = live ?? ProviderUsage()
        if live == nil {
            // 日志和上一轮结果里取较新的一份；过期的周期不算
            let known = [logged.map { Self.discardingExpiredWindows($0) }, old].compactMap { $0 }.filter(\.hasWindows)
            if let latest = known.max(by: { ($0.fetchedAt ?? .distantPast) < ($1.fetchedAt ?? .distantPast) }) {
                result = latest
                result.isCached = true
            }
            // 令牌几小时就过期，只要还有这一周期的缓存就不当成错误
            result.error = signedIn || !result.hasWindows ? error : nil
        }
        result.plan = live?.plan ?? logged?.plan ?? old?.plan
        result = QuotaIdentity.bound(result, source: "grok", ownerID: owner)
        result.accountEmail = email
        return result
    }

    private func holdGrok(isCursor: Bool, _ outcome: HTTPOutcome) {
        nextGrokAllowed[isCursor] = pollTime().addingTimeInterval(
            Self.backoffInterval(retryAfter: outcome.retryAfter, rateLimited: true))
    }

    private func cursorObject(_ method: String, token: String) -> [String: Any]? {
        guard let outcome = requestHandler(GrokUsage.cursorRequest(method, token: token)) else { return nil }
        if outcome.status == 429 { holdGrok(isCursor: true, outcome) }
        guard (200...299).contains(outcome.status) else { return nil }
        return (try? JSONSerialization.jsonObject(with: outcome.data)) as? [String: Any]
    }

    private func fetchCodex() -> ProviderUsage {
        switch codexCredentialsProvider() {
        case let .success(credentials):
            let usage = fetchCodex(credentials: credentials, identify: true)
            return automaticCodexUsage(usage, credentials: credentials)
        case let .failure(error):
            return QuotaIdentity.bound(ProviderUsage(error: error.localizedDescription), source: "codex-unavailable")
        }
    }

    private func automaticCodexUsage(_ usage: ProviderUsage,
                                     credentials: (token: String, account: String?)) -> ProviderUsage {
        let owner = Self.codexQuotaOwner(token: credentials.token, account: credentials.account)
        var value = automaticUsage(usage, source: "codex-oauth", credential: credentials.token,
                                   localOwner: owner, requestScope: credentials.account)
        if value.quotaOwnerID == owner {
            let claims = Self.jwtClaims(credentials.token)
            let profile = claims?["https://api.openai.com/profile"] as? [String: Any]
            value.accountEmail = (profile?["email"] as? String).flatMap(AccountCrypto.normalizedEmail)
            if value.plan == nil, owner != nil {
                value.plan = Self.codexJWTPlan(
                    token: credentials.token,
                    requestAccount: credentials.account,
                    responseUserID: nil,
                    responseAccountID: nil
                )
            }
        }
        return value
    }

    static func codexJWTPlan(token: String, requestAccount: String?,
                             responseUserID: String?, responseAccountID: String?) -> String? {
        let claims = jwtClaims(token)
        let auth = claims?["https://api.openai.com/auth"] as? [String: Any]
        let jwtUser = auth?["chatgpt_user_id"] as? String ?? auth?["user_id"] as? String ?? claims?["sub"] as? String
        let jwtAccount = auth?["chatgpt_account_id"] as? String
        if let requestAccount, !requestAccount.isEmpty, jwtAccount != requestAccount { return nil }
        if let responseAccountID, !responseAccountID.isEmpty, jwtAccount != responseAccountID { return nil }
        if let responseUserID, !responseUserID.isEmpty, jwtUser != responseUserID { return nil }
        return UsagePlan.normalize(auth?["chatgpt_plan_type"] as? String)
    }

    static func codexQuotaOwner(token: String, account: String?) -> String? {
        let claims = jwtClaims(token)
        let auth = claims?["https://api.openai.com/auth"] as? [String: Any]
        let user = auth?["chatgpt_user_id"] as? String ?? auth?["user_id"] as? String ?? claims?["sub"] as? String
        let workspace = account ?? auth?["chatgpt_account_id"] as? String
        // The workspace ID can be shared by several users.
        return QuotaIdentity.account("codex-oauth", parts: [user, workspace])
    }

    func fetchCodex(credentials: (token: String, account: String?), identify: Bool = false) -> ProviderUsage {
        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
        request.timeoutInterval = 20
        request.setValue("Bearer \(credentials.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let account = credentials.account { request.setValue(account, forHTTPHeaderField: "ChatGPT-Account-Id") }
        guard let outcome = requestHandler(request) else {
            return ProviderUsage(error: tr("Codex 用量请求失败", "Codex usage request failed"))
        }
        let data = outcome.data
        let status = outcome.status
        guard (200...299).contains(status) else {
            noteRetryAfter(outcome)
            let error = status == 401 || status == 403
                ? tr("Codex 凭据过期，请运行 codex 重新登录",
                     "Codex credentials expired — run codex to sign in again")
                : status == 429 ? tr("Codex 用量 HTTP 429，稍后自动重试",
                                     "Codex usage HTTP 429 — will retry automatically")
                : tr("Codex 用量 HTTP \(status)", "Codex usage HTTP \(status)")
            return ProviderUsage(error: error)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["rate_limit"] is [String: Any] else {
            return ProviderUsage(error: tr("Codex 用量响应解析失败", "Failed to parse Codex usage response"))
        }
        var usage = Self.codexUsage(json, fetchedAt: Date())
        if usage.plan == nil {
            usage.plan = Self.codexJWTPlan(
                token: credentials.token,
                requestAccount: credentials.account,
                responseUserID: json["user_id"] as? String,
                responseAccountID: json["account_id"] as? String
            )
        }
        if identify {
            usage.quotaOwnerID = QuotaIdentity.account("codex-oauth",
                parts: [json["user_id"] as? String, json["account_id"] as? String ?? credentials.account])
        }
        return usage
    }

    static func codexUsage(_ json: [String: Any], fetchedAt: Date,
                           now: Date = Date()) -> ProviderUsage {
        let windows = codexWindows(json["rate_limit"] as? [String: Any] ?? [:], now: now)
        return ProviderUsage(
            primary: windows.primary,
            weekly: windows.weekly,
            scopedLimits: codexScopedLimits(json, now: now),
            extraUsage: codexExtraUsage(json),
            creditBalance: codexCreditBalance(json),
            plan: UsagePlan.normalize(json["plan_type"] as? String),
            fetchedAt: fetchedAt
        )
    }

    /// Codex 的按量额度（spend control）。三处都可能放它，按这个顺序取第一个
    /// 能用的：响应根、`rate_limit` 里、`spend_control` 里。
    ///
    /// 单位是**积分**不是货币——OpenAI 的支出控制按 credit 计，所以这里标
    /// `credits`，显示端据此不加货币符号。
    static func codexExtraUsage(_ json: [String: Any]) -> ExtraUsage? {
        let candidates = [
            json["individual_limit"],
            (json["rate_limit"] as? [String: Any])?["individual_limit"],
            (json["spend_control"] as? [String: Any])?["individual_limit"],
        ]
        guard let object = candidates.compactMap({ $0 as? [String: Any] }).first,
              let limit = flexibleDouble(object["limit"]), limit > 0 else { return nil }
        // `used` 缺席时从剩余百分比反推：接口两种都给过，缺一个不该让整块消失
        let remaining = flexibleDouble(object["remaining_percent"])
            ?? flexibleDouble(object["remainingPercent"])
        let used = flexibleDouble(object["used"])
            ?? remaining.map { limit * min(100, max(0, 100 - $0)) / 100 }
            ?? 0
        let percent = remaining.map { 100 - $0 } ?? used / limit * 100
        return ExtraUsage(used: used, limit: limit,
                          percent: min(100, max(0, percent)),
                          unit: ExtraUsage.creditsUnit)
    }

    /// 积分余额。只有接口说这个账号确实有积分池时才返回——给每个 Plus 用户
    /// 挂一行「余额 0」是噪声。`balance` 实测是字符串 `"0"`，数字也见过，两种都收。
    static func codexCreditBalance(_ json: [String: Any]) -> Double? {
        guard let credits = json["credits"] as? [String: Any],
              credits["has_credits"] as? Bool == true else { return nil }
        return flexibleDouble(credits["balance"])
    }

    /// 同一个字段在不同账号上见过数字和字符串两种写法，都接受；接不住返回 nil，
    /// 而不是当成 0——一个凭空的 0 会被读成「额度用光了」。
    static func flexibleDouble(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.doubleValue
        }
        if let text = value as? String {
            return Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    /// `additional_rate_limits` 是与 primary/secondary 并列、只对某个模型生效的
    /// 额外限额（例如 Codex Spark）。落到与 Claude 同一个 `scopedLimits` 字段：
    /// 两家问的是同一个问题——总额度还够，但这个模型自己的那份还剩多少。
    ///
    /// 一条限额可能同时有 5 小时和周两个窗口，各占一行；只有一个窗口就只出一行。
    static func codexScopedLimits(_ json: [String: Any], now: Date = Date()) -> [ScopedLimit] {
        var result: [ScopedLimit] = []
        var seen: Set<String> = []
        for entry in json["additional_rate_limits"] as? [[String: Any]] ?? [] {
            let name = ((entry["limit_name"] as? String) ?? (entry["metered_feature"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let windows = codexWindows(entry["rate_limit"] as? [String: Any] ?? [:], now: now)
            for (suffix, window) in [("", windows.primary),
                                     (tr(" 周", " weekly"), windows.weekly)] {
                guard window.percent != nil else { continue }
                let title = name + suffix
                guard seen.insert(title.lowercased()).inserted else { continue }
                result.append(ScopedLimit(id: title, title: title, window: window))
            }
        }
        return result
    }

    static func codexWindows(_ limits: [String: Any],
                             now: Date = Date()) -> (primary: UsageWindow, weekly: UsageWindow) {
        var primary = UsageWindow()
        var weekly = UsageWindow()
        let values = [limits["primary_window"], limits["secondary_window"]]

        for (index, value) in values.enumerated() {
            guard let object = value as? [String: Any] else { continue }
            let window = epochWindow(object, now: now)
            if let seconds = (object["limit_window_seconds"] as? NSNumber)?.intValue {
                if seconds >= 6 * 24 * 60 * 60 {
                    weekly = window
                } else {
                    primary = window
                }
            } else if index == 0 {
                primary = window
            } else {
                weekly = window
            }
        }
        return (primary, weekly)
    }

    static func codexLogWindows(_ limits: [String: Any]) -> (primary: UsageWindow, weekly: UsageWindow) {
        var converted = [String: Any]()
        for (source, target) in [("primary", "primary_window"), ("secondary", "secondary_window")] {
            guard let value = limits[source] as? [String: Any] else { continue }
            var window = value
            if let minutes = (value["window_minutes"] as? NSNumber)?.intValue {
                window["limit_window_seconds"] = minutes * 60
            }
            if let reset = value["resets_at"] { window["reset_at"] = reset }
            converted[target] = window
        }
        return codexWindows(converted)
    }

    enum CredentialError: LocalizedError, Equatable {
        case elinkClaudeCredential(String)
        case claudeKeychainUnavailable
        case claudeKeychain(Int32)
        case invalidClaudeCredentials
        case expiredClaudeCredentials
        case missingCodexFile
        case invalidCodexCredentials
        case expiredCodexCredentials
        case missingGeminiFile
        case invalidGeminiCredentials
        case expiredGeminiCredentials

        var errorDescription: String? {
            switch self {
            case let .elinkClaudeCredential(message):
                return tr("Elink Claude 凭据不可用：\(message)",
                          "Elink Claude credential unavailable: \(message)")
            case .claudeKeychainUnavailable:
                return tr("无法调用 macOS Keychain 读取 Claude 凭据",
                          "Cannot access macOS Keychain to read Claude credentials")
            case let .claudeKeychain(status):
                return tr("Keychain 中未找到或无法访问 Claude 凭据（security \(status)）",
                          "Claude credentials not found or inaccessible in Keychain (security \(status))")
            case .invalidClaudeCredentials:
                return tr("Claude 凭据格式无效，请运行 claude 重新登录",
                          "Invalid Claude credentials — run claude to sign in again")
            // 走到这条消息时委托刷新已经试过一次了，而且 refresh token 通常还有
            // 好几周有效期——「重新登录」是多余的动作。
            case .expiredClaudeCredentials:
                return tr("Claude 凭据已过期且自动续期失败，请运行一次 claude",
                          "Claude credentials expired; auto-renew failed — run claude once")
            case .missingCodexFile:
                return tr("未找到 ~/.codex/auth.json，请运行 codex 重新登录",
                          "~/.codex/auth.json not found — run codex to sign in again")
            case .invalidCodexCredentials:
                return tr("Codex 凭据格式无效，请运行 codex 重新登录",
                          "Invalid Codex credentials — run codex to sign in again")
            case .expiredCodexCredentials:
                return tr("Codex 凭据已过期，请运行 codex 重新登录",
                          "Codex credentials expired — run codex to sign in again")
            case .missingGeminiFile:
                return tr("未找到 ~/.gemini/oauth_creds.json，请运行 gemini 登录",
                          "~/.gemini/oauth_creds.json not found — run gemini to sign in")
            case .invalidGeminiCredentials:
                return tr("Gemini 凭据格式无效，请运行 gemini 重新登录",
                          "Invalid Gemini credentials — run gemini to sign in again")
            case .expiredGeminiCredentials:
                return tr("Gemini 凭据已过期且自动续期失败，请运行 gemini 重新登录",
                          "Gemini credentials expired; auto-renew failed — run gemini to sign in again")
            }
        }
    }

    // MARK: - Gemini Code Assist

    private static let geminiCodeAssistBaseURL =
        "https://cloudcode-pa.googleapis.com/v1internal"

    /// 运行时解析本机 Gemini CLI 的 OAuth desktop client 配置，绝不在仓库中硬编码
    /// 第三方 client secret。优先读环境变量，其次读本机已安装的 `@google/gemini-cli`
    /// bundle；取不到则返回 nil，降级为直接使用现有 `access_token`。
    private static func geminiOAuthClientConfig() -> (id: String, secret: String)? {
        let env = ProcessInfo.processInfo.environment
        if let id = env["GEMINI_OAUTH_CLIENT_ID"], !id.isEmpty,
           let secret = env["GEMINI_OAUTH_CLIENT_SECRET"], !secret.isEmpty {
            return (id, secret)
        }
        let candidates = geminiCLIBundleDirs()
        let idRegex = try? NSRegularExpression(pattern: #"OAUTH_CLIENT_ID\s*=\s*["']([^"']+)["']"#)
        let secretRegex = try? NSRegularExpression(pattern: #"OAUTH_CLIENT_SECRET\s*=\s*["']([^"']+)["']"#)
        for dir in candidates {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for name in files where name.hasSuffix(".js") {
                let path = (dir as NSString).appendingPathComponent(name)
                guard let text = try? String(contentsOfFile: path, encoding: .utf8),
                      text.contains("OAUTH_CLIENT_SECRET") else { continue }
                let ns = text as NSString
                let range = NSRange(location: 0, length: ns.length)
                if let idMatch = idRegex?.firstMatch(in: text, range: range),
                   let secretMatch = secretRegex?.firstMatch(in: text, range: range),
                   idMatch.numberOfRanges > 1, secretMatch.numberOfRanges > 1 {
                    let id = ns.substring(with: idMatch.range(at: 1))
                    let secret = ns.substring(with: secretMatch.range(at: 1))
                    if !id.isEmpty && !secret.isEmpty { return (id, secret) }
                }
            }
        }
        return nil
    }

    /// 本机可能装有 `@google/gemini-cli` 的 bundle 目录。先顺着 PATH 与常见 bin
    /// 目录里 `gemini` 的符号链接找到真实安装（覆盖 Homebrew formula、
    /// ~/.npm-global 等），再补上全局 npm、Homebrew Cellar 与 nvm / volta / fnm
    /// 的默认位置：Finder 启动的 app 拿不到 shell 里的 PATH。
    static func geminiCLIBundleDirs(
        home: String = NSHomeDirectory(),
        path: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> [String] {
        let fm = FileManager.default
        let pkg = "@google/gemini-cli"
        var dirs: [String] = []
        func add(_ dir: String) {
            if !dirs.contains(dir), fm.fileExists(atPath: dir) { dirs.append(dir) }
        }
        func children(_ dir: String) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted(by: >)
                .map { (dir as NSString).appendingPathComponent($0) }
        }
        let binDirs = (path ?? "").split(separator: ":").map(String.init) + [
            "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.npm-global/bin",
        ]
        for bin in binDirs {
            let link = (bin as NSString).appendingPathComponent("gemini")
            guard fm.fileExists(atPath: link) else { continue }
            let real = URL(fileURLWithPath: link).resolvingSymlinksInPath().path
            if let r = real.range(of: "/\(pkg)/") { add(String(real[..<r.upperBound]) + "bundle") }
        }
        var roots = [
            "/opt/homebrew/lib/node_modules", "/usr/local/lib/node_modules",
            "\(home)/.npm-global/lib/node_modules",
            "\(home)/.volta/tools/image/packages/\(pkg)/lib/node_modules",
        ]
        for cellar in ["/opt/homebrew/Cellar/gemini-cli", "/usr/local/Cellar/gemini-cli"] {
            roots += children(cellar).map { "\($0)/libexec/lib/node_modules" }
        }
        roots += children("\(home)/.nvm/versions/node").map { "\($0)/lib/node_modules" }
        for fnm in ["\(home)/.local/share/fnm/node-versions",
                    "\(home)/Library/Application Support/fnm/node-versions"] {
            roots += children(fnm).map { "\($0)/installation/lib/node_modules" }
        }
        for root in roots { add("\(root)/\(pkg)/bundle") }
        return dirs
    }

    struct GeminiCredentials: Equatable {
        let accessToken: String?
        let refreshToken: String?
        let expiresAt: Date?
        var quotaSubject: String? = nil
        var email: String? = nil

        var cacheIdentity: String {
            if let refreshToken, !refreshToken.isEmpty { return "refresh:\(refreshToken)" }
            if let accessToken, !accessToken.isEmpty { return "access:\(accessToken)" }
            return ""
        }

        func accessTokenIsValid(at now: Date = Date()) -> Bool {
            guard let accessToken, !accessToken.isEmpty else { return false }
            guard let expiresAt else { return true }
            return expiresAt.timeIntervalSince(now) > 60
        }
    }

    static func geminiCredentials(fileData: Data) -> Result<GeminiCredentials, CredentialError> {
        guard let json = try? JSONSerialization.jsonObject(with: fileData) as? [String: Any] else {
            return .failure(.invalidGeminiCredentials)
        }
        let accessToken = (json["access_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let refreshToken = (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard accessToken != nil || refreshToken != nil else {
            return .failure(.invalidGeminiCredentials)
        }
        var expiresAt: Date?
        if let rawExpiry = (json["expiry_date"] as? NSNumber)?.doubleValue {
            let seconds = rawExpiry > 10_000_000_000 ? rawExpiry / 1000 : rawExpiry
            expiresAt = Date(timeIntervalSince1970: seconds)
        }
        let claims = (json["id_token"] as? String).flatMap(jwtClaims)
        let issuer = claims?["iss"] as? String
        let isGoogleIssuer = issuer == "https://accounts.google.com" || issuer == "accounts.google.com"
        let subject = isGoogleIssuer ? claims?["sub"] as? String : nil
        let emailUnverified = (claims?["email_verified"] as? Bool) == false
            || (claims?["email_verified"] as? String)?.lowercased() == "false"
        let email = (isGoogleIssuer && !emailUnverified)
            ? (claims?["email"] as? String).flatMap(AccountCrypto.normalizedEmail) : nil
        return .success(GeminiCredentials(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            quotaSubject: subject,
            email: email
        ))
    }

    /// 返回 nil 表示本机未安装/未配置 Gemini CLI，调用方按「未配置」静默跳过。
    private static func defaultGeminiCredentialsFromDisk() -> Result<GeminiCredentials, CredentialError>? {
        if let envToken = ProcessInfo.processInfo.environment["GOOGLE_CLOUD_ACCESS_TOKEN"],
           !envToken.isEmpty {
            return .success(GeminiCredentials(accessToken: envToken, refreshToken: nil, expiresAt: nil))
        }
        let file = ("~/.gemini/oauth_creds.json" as NSString).expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: file) else {
            return nil
        }
        return Self.geminiCredentials(fileData: data)
    }

    private func resolveGeminiAccessToken(_ creds: GeminiCredentials, forceRefresh: Bool) -> String? {
        let identity = creds.cacheIdentity
        if geminiAccessTokenCache?.identity != identity { geminiAccessTokenCache = nil }
        if geminiCodeAssistCache?.identity != identity { geminiCodeAssistCache = nil }
        if !forceRefresh, creds.accessTokenIsValid() { return creds.accessToken }
        if !forceRefresh, let cached = geminiAccessTokenCache,
           cached.expiresAt.timeIntervalSinceNow > 60 {
            return cached.token
        }
        guard let refreshToken = creds.refreshToken,
              let refreshed = refreshGeminiOAuthToken(refreshToken: refreshToken) else { return nil }
        geminiAccessTokenCache = (identity, refreshed.token, refreshed.expiresAt)
        return refreshed.token
    }

    private func refreshGeminiOAuthToken(refreshToken: String) -> (token: String, expiresAt: Date)? {
        guard let client = Self.geminiOAuthClientConfig() else { return nil }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        func formEncode(_ value: String) -> String {
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
        }
        let pairs = [
            ("client_id", client.id),
            ("client_secret", client.secret),
            ("refresh_token", refreshToken),
            ("grant_type", "refresh_token"),
        ]
        let body = pairs.map { "\(formEncode($0.0))=\(formEncode($0.1))" }.joined(separator: "&")
        request.httpBody = Data(body.utf8)
        guard let outcome = requestHandler(request), outcome.status == 200,
              let json = try? JSONSerialization.jsonObject(with: outcome.data) as? [String: Any],
              let token = json["access_token"] as? String, !token.isEmpty else {
            return nil
        }
        let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        return (token, Date().addingTimeInterval(expiresIn))
    }

    private func environmentGeminiProjectID(useEnvironment: Bool) -> String? {
        guard useEnvironment else { return nil }
        for key in ["GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT_ID"] {
            if let envProject = ProcessInfo.processInfo.environment[key], !envProject.isEmpty {
                return envProject
            }
        }
        return nil
    }

    private func loadGeminiCodeAssist(
        token: String,
        identity: String,
        requestedProjectID: String?,
        now: Date
    ) -> (projectID: String?, plan: String?)? {
        if let blockedUntil = geminiCodeAssistBlockedUntil[identity], now < blockedUntil {
            return nil
        }
        var request = URLRequest(url: URL(string: "\(Self.geminiCodeAssistBaseURL):loadCodeAssist")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var body: [String: Any] = [
            "metadata": [
                "ideType": "IDE_UNSPECIFIED",
                "platform": "PLATFORM_UNSPECIFIED",
                "pluginType": "GEMINI",
            ]
        ]
        if let requestedProjectID, !requestedProjectID.isEmpty {
            body["cloudaicompanionProject"] = requestedProjectID
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let outcome = requestHandler(request) else {
            return nil
        }
        if outcome.status == 429 || outcome.status == 503 {
            let delay = outcome.retryAfter.map { min(max($0, 60), 3600) } ?? 300
            geminiCodeAssistBlockedUntil[identity] = now.addingTimeInterval(delay)
            return nil
        }
        guard outcome.status == 200,
              let json = try? JSONSerialization.jsonObject(with: outcome.data) as? [String: Any] else {
            return nil
        }
        geminiCodeAssistBlockedUntil.removeValue(forKey: identity)
        let project: String?
        if let value = json["cloudaicompanionProject"] as? String, !value.isEmpty {
            project = value
        } else if let projectObj = json["cloudaicompanionProject"] as? [String: Any],
                  let id = projectObj["id"] as? String, !id.isEmpty {
            project = id
        } else {
            project = nil
        }
        let paidTier = json["paidTier"] as? [String: Any]
        let currentTier = json["currentTier"] as? [String: Any]
        let plan = UsagePlan.normalize(paidTier?["name"] as? String)
            ?? UsagePlan.normalize(paidTier?["id"] as? String)
            ?? UsagePlan.normalize(currentTier?["name"] as? String)
            ?? UsagePlan.normalize(currentTier?["id"] as? String)
        return (project, plan)
    }

    private enum AntigravityLoginState: Equatable {
        case signedIn(String)
        case signedOut
        case unknown

        static func parse(_ data: Data?) -> Self {
            guard let data else { return .unknown }
            if AntigravityLogin.isSignedOut(data) { return .signedOut }
            if let email = UsageFetcher.antigravityLoginEmail(data) { return .signedIn(email) }
            return .unknown
        }

        var email: String? {
            if case let .signedIn(email) = self { return email }
            return nil
        }

        var isSignedOut: Bool { self == .signedOut }
        var isUnknown: Bool { self == .unknown }
    }

    private struct AntigravityLogin {
        let before: AntigravityLoginState
        let after: AntigravityLoginState

        init(before: AntigravityLoginState = .unknown, after: AntigravityLoginState = .unknown) {
            self.before = before
            self.after = after
        }

        var signedOut: Bool {
            before.isSignedOut || after.isSignedOut
        }

        var isCompletelyUnknown: Bool {
            before.isUnknown && after.isUnknown
        }

        var email: String? {
            guard !signedOut else { return nil }
            return after.email ?? before.email
        }

        var verifiedEmail: String? {
            guard !signedOut, case let .signedIn(email) = before, after == .signedIn(email) else {
                return nil
            }
            return email
        }

        static func isSignedOut(_ data: Data) -> Bool {
            let line = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return line == "Error: not signed in; run 'agy login' to sign in" || line == "Not signed in."
        }

        func accepts(_ usage: ProviderUsage, fresh: Bool) -> Bool {
            if signedOut { return false }
            if let verified = verifiedEmail {
                guard let owner = usage.quotaOwnerID else { return fresh }
                return owner == QuotaIdentity.antigravity(email: verified)
            }
            if let hinted = email {
                guard let owner = usage.quotaOwnerID else {
                    return fresh && (before == .unknown || before == .signedIn(hinted))
                }
                return fresh && owner == QuotaIdentity.antigravity(email: hinted)
            }
            return usage.quotaOwnerID == nil || fresh
        }
    }

    private struct AntigravityCLIObservation {
        let usage: ProviderUsage?
        let login: AntigravityLogin
        let confirmedEmail: String?
        let freshPlanObservedAt: Date?
        let needsQuickRetry: Bool
        let preservedExisting: Bool
    }

    private struct AntigravityObservation {
        let usage: ProviderUsage?
        let login: AntigravityLogin
        let confirmedEmail: String?
        let resolvedPlan: (ownerID: String, plan: String, observedAt: Date)?
        let needsQuickRetry: Bool
        let preservedExisting: Bool
    }

    private static func newestPlan(
        _ candidates: [(plan: String, observedAt: Date)?]
    ) -> (plan: String, observedAt: Date)? {
        var best: (plan: String, observedAt: Date)?
        for candidate in candidates.compactMap({ $0 }) {
            if let current = best {
                if candidate.observedAt > current.observedAt {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }
        return best
    }

    private func validInMemoryAntigravityPlan(
        ownerID: String,
        now: Date
    ) -> (plan: String, observedAt: Date)? {
        lock.holding {
            guard let record = storedAntigravityPlan,
                  record.ownerID == ownerID,
                  record.observedAt <= now.addingTimeInterval(60),
                  now.timeIntervalSince(record.observedAt) <= UsageStore.accountPlanMaxAge else {
                return nil
            }
            return (record.plan, record.observedAt)
        }
    }

    private func clearAntigravitySignedOutLocked(before: AntigravityLoginState) {
        antigravityLogin = AntigravityLogin(before: before, after: .signedOut)
        observedAntigravityLoginEmail = nil
        lastVerifiedAntigravityEmail = nil
        storedAntigravityPlan = nil
        storedAntigravity = nil
        storedLocalAccounts.antigravity = nil
    }

    private func preservedVerifiedAntigravity(
        at now: Date,
        expectedGeneration: UInt64
    ) -> ProviderUsage? {
        lock.holding {
            guard antigravityRetryGeneration == expectedGeneration,
                  let prior = storedAntigravity,
                  let priorOwner = prior.quotaOwnerID,
                  let verifiedEmail = lastVerifiedAntigravityEmail,
                  priorOwner == QuotaIdentity.antigravity(email: verifiedEmail) else {
                return nil
            }
            var retained = Self.discardingExpiredAntigravityWindows(prior, now: now)
            guard retained.hasWindows else { return nil }
            retained.isCached = true
            return retained
        }
    }

    private func resolveAntigravityPlan(
        for usage: inout ProviderUsage,
        freshPlanObservedAt: Date?,
        expectedGeneration: UInt64
    ) -> (ownerID: String, plan: String, observedAt: Date)? {
        guard let owner = usage.quotaOwnerID else { return nil }
        let now = pollTime()
        if let observedAt = freshPlanObservedAt,
           let plan = UsagePlan.normalize(usage.plan),
           observedAt <= now.addingTimeInterval(60),
           now.timeIntervalSince(observedAt) <= UsageStore.accountPlanMaxAge {
            if lock.holding({ antigravityRetryGeneration == expectedGeneration }) {
                cacheStore?.cacheAccountPlan(ownerID: owner, plan: plan, observedAt: observedAt)
            }
            let persisted = cacheStore?.cachedAccountPlanRecord(ownerID: owner, now: now)
            let inMemory = validInMemoryAntigravityPlan(ownerID: owner, now: now)
            if let best = Self.newestPlan([(plan, observedAt), persisted, inMemory]) {
                usage.plan = best.plan
                return (owner, best.plan, best.observedAt)
            }
            usage.plan = plan
            return (owner, plan, observedAt)
        }
        // Not a fresh plan observation: never trust or re-persist an inherited or preserved plan.
        usage.plan = nil
        let statusline = Self.cachedAntigravityPlanWithDate(
            forOwnerID: owner,
            path: antigravityStatuslineFilePath,
            now: now
        )
        let statuslineCandidate: (plan: String, observedAt: Date)? = statusline.flatMap {
            guard $0.modified <= now.addingTimeInterval(60),
                  now.timeIntervalSince($0.modified) <= UsageStore.accountPlanMaxAge else {
                return nil
            }
            if lock.holding({ antigravityRetryGeneration == expectedGeneration }) {
                cacheStore?.cacheAccountPlan(ownerID: owner, plan: $0.plan, observedAt: $0.modified)
            }
            return ($0.plan, $0.modified)
        }
        let persisted = cacheStore?.cachedAccountPlanRecord(ownerID: owner, now: now)
        let inMemory = validInMemoryAntigravityPlan(ownerID: owner, now: now)
        guard let best = Self.newestPlan([statuslineCandidate, persisted, inMemory]) else {
            return nil
        }
        usage.plan = best.plan
        return (owner, best.plan, best.observedAt)
    }

    private func fetchAntigravity(expectedGeneration: UInt64) -> AntigravityObservation {
        let observation = fetchGeminiFromAntigravityCLI(expectedGeneration: expectedGeneration)
        let login = observation.login
        if var live = observation.usage, live.quotaOwnerID != nil {
            let resolvedPlan = resolveAntigravityPlan(
                for: &live,
                freshPlanObservedAt: observation.freshPlanObservedAt,
                expectedGeneration: expectedGeneration
            )
            return AntigravityObservation(
                usage: live,
                login: login,
                confirmedEmail: observation.confirmedEmail,
                resolvedPlan: resolvedPlan,
                needsQuickRetry: observation.needsQuickRetry,
                preservedExisting: observation.preservedExisting
            )
        }
        guard let cached = Self.cachedAntigravityGeminiUsage(
            path: antigravityStatuslineFilePath,
            now: pollTime()
        ), login.accepts(cached.usage, fresh: cached.fresh) else {
            return AntigravityObservation(
                usage: observation.usage,
                login: login,
                confirmedEmail: observation.confirmedEmail,
                resolvedPlan: nil,
                needsQuickRetry: observation.needsQuickRetry,
                preservedExisting: false
            )
        }
        // Anonymous live windows can only be replaced by a complete fresh observation.
        if observation.usage != nil, !cached.fresh || cached.usage.quotaOwnerID == nil {
            return AntigravityObservation(
                usage: observation.usage,
                login: login,
                confirmedEmail: observation.confirmedEmail,
                resolvedPlan: nil,
                needsQuickRetry: observation.needsQuickRetry,
                preservedExisting: false
            )
        }
        var usage = cached.usage
        usage.isCached = observation.usage != nil || !cached.fresh
        var confirmedEmail = observation.confirmedEmail
        var resolvedPlan: (ownerID: String, plan: String, observedAt: Date)?
        if let owner = usage.quotaOwnerID {
            if confirmedEmail == nil,
               let email = login.verifiedEmail,
               owner == QuotaIdentity.antigravity(email: email) {
                confirmedEmail = email
            }
            let freshPlanAt = UsagePlan.normalize(usage.plan) != nil ? usage.fetchedAt : nil
            resolvedPlan = resolveAntigravityPlan(
                for: &usage,
                freshPlanObservedAt: freshPlanAt,
                expectedGeneration: expectedGeneration
            )
        }
        return AntigravityObservation(
            usage: usage,
            login: login,
            confirmedEmail: confirmedEmail,
            resolvedPlan: resolvedPlan,
            needsQuickRetry: observation.needsQuickRetry,
            preservedExisting: false
        )
    }

    private func fetchGeminiFromAntigravityCLI(
        expectedGeneration: UInt64
    ) -> AntigravityCLIObservation {
        // Resolve agy once so both login checks use the same CLI as the quota request.
        let readUsage: () -> Data?
        let readLogin: () -> Data?
        if let antigravityUsageProvider {
            readUsage = antigravityUsageProvider
            readLogin = antigravityLoginProvider ?? { nil }
        } else {
            guard let binary = Self.antigravityBinary() else {
                return AntigravityCLIObservation(
                    usage: nil,
                    login: AntigravityLogin(),
                    confirmedEmail: nil,
                    freshPlanObservedAt: nil,
                    needsQuickRetry: false,
                    preservedExisting: false
                )
            }
            readUsage = { Self.runAntigravityCLI(binary: binary, arguments: ["usage", "--json"], timeout: 20) }
            readLogin = { Self.runAntigravityCLI(binary: binary, arguments: ["login", "--status"], timeout: 5) }
        }
        var beforeState = AntigravityLoginState.parse(readLogin())
        if beforeState.isUnknown {
            beforeState = AntigravityLoginState.parse(readLogin())
        }
        let (stale, previousVerified) = lock.holding { () -> (Bool, String?) in
            guard antigravityRetryGeneration == expectedGeneration else {
                return (true, nil)
            }
            switch beforeState {
            case let .signedIn(email):
                observedAntigravityLoginEmail = email
            case .signedOut:
                clearAntigravitySignedOutLocked(before: .signedOut)
            case .unknown:
                break
            }
            return (false, lastVerifiedAntigravityEmail)
        }
        guard !stale else {
            return AntigravityCLIObservation(
                usage: nil,
                login: AntigravityLogin(),
                confirmedEmail: nil,
                freshPlanObservedAt: nil,
                needsQuickRetry: false,
                preservedExisting: false
            )
        }
        if beforeState.isSignedOut {
            return AntigravityCLIObservation(
                usage: nil,
                login: AntigravityLogin(before: .signedOut, after: .signedOut),
                confirmedEmail: nil,
                freshPlanObservedAt: nil,
                needsQuickRetry: false,
                preservedExisting: false
            )
        }
        let data = readUsage()
        var afterState = AntigravityLoginState.parse(readLogin())
        if case .signedIn = beforeState, afterState.isUnknown {
            afterState = AntigravityLoginState.parse(readLogin())
        }

        let login = AntigravityLogin(before: beforeState, after: afterState)

        if login.signedOut {
            lock.holding {
                guard antigravityRetryGeneration == expectedGeneration else { return }
                clearAntigravitySignedOutLocked(before: beforeState)
            }
            return AntigravityCLIObservation(
                usage: nil,
                login: login,
                confirmedEmail: nil,
                freshPlanObservedAt: nil,
                needsQuickRetry: false,
                preservedExisting: false
            )
        }

        let confirmedEmail: String?
        switch (beforeState, afterState) {
        case let (.signedIn(a), .signedIn(b)):
            confirmedEmail = (a == b) ? a : nil
        case let (.unknown, .signedIn(a)), let (.signedIn(a), .unknown):
            confirmedEmail = (previousVerified == a) ? a : nil
        default:
            confirmedEmail = nil
        }

        let now = pollTime()
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var usage = Self.antigravityCLIUsage(json, fetchedAt: now, now: now) else {
            if login.isCompletelyUnknown {
                let preserved = preservedVerifiedAntigravity(at: now, expectedGeneration: expectedGeneration)
                return AntigravityCLIObservation(
                    usage: preserved,
                    login: login,
                    confirmedEmail: nil,
                    freshPlanObservedAt: nil,
                    needsQuickRetry: true,
                    preservedExisting: preserved != nil
                )
            }
            return AntigravityCLIObservation(
                usage: nil,
                login: login,
                confirmedEmail: confirmedEmail,
                freshPlanObservedAt: nil,
                needsQuickRetry: false,
                preservedExisting: false
            )
        }

        let freshPlanObservedAt: Date? = UsagePlan.normalize(usage.plan) != nil ? now : nil

        if usage.quotaOwnerID != nil {
            let accepted = login.accepts(usage, fresh: true) ? usage : nil
            return AntigravityCLIObservation(
                usage: accepted,
                login: login,
                confirmedEmail: confirmedEmail,
                freshPlanObservedAt: accepted != nil ? freshPlanObservedAt : nil,
                needsQuickRetry: false,
                preservedExisting: false
            )
        }

        if login.isCompletelyUnknown {
            if let preserved = preservedVerifiedAntigravity(at: now, expectedGeneration: expectedGeneration) {
                return AntigravityCLIObservation(
                    usage: preserved,
                    login: login,
                    confirmedEmail: nil,
                    freshPlanObservedAt: nil,
                    needsQuickRetry: true,
                    preservedExisting: true
                )
            }
            return AntigravityCLIObservation(
                usage: usage,
                login: login,
                confirmedEmail: nil,
                freshPlanObservedAt: nil,
                needsQuickRetry: true,
                preservedExisting: false
            )
        }

        // Only fill an omitted identity. Conflicting or malformed fields must
        // never be overridden by the login of a separate command.
        guard let email = confirmedEmail,
              Self.antigravityEmailFields(json).isEmpty,
              let owner = QuotaIdentity.antigravity(email: email) else {
            return AntigravityCLIObservation(
                usage: usage,
                login: login,
                confirmedEmail: confirmedEmail,
                freshPlanObservedAt: nil,
                needsQuickRetry: false,
                preservedExisting: false
            )
        }
        usage.quotaOwnerID = owner
        usage.accountEmail = email
        return AntigravityCLIObservation(
            usage: usage,
            login: login,
            confirmedEmail: confirmedEmail,
            freshPlanObservedAt: freshPlanObservedAt,
            needsQuickRetry: false,
            preservedExisting: false
        )
    }

    static let antigravityBinaryCandidates = [
        "~/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy",
    ]

    static func antigravityBinary(
        candidates: [String] = antigravityBinaryCandidates,
        pathEnv: String? = ProcessInfo.processInfo.environment["PATH"],
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        cliBinary("agy", candidates: candidates, pathEnv: pathEnv, isExecutable: isExecutable)
    }

    static func cliBinary(_ name: String, candidates: [String],
                          pathEnv: String? = ProcessInfo.processInfo.environment["PATH"],
                          isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        var paths: [String] = []
        if let pathEnv {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                paths.append((String(dir) as NSString).appendingPathComponent(name))
            }
        }
        paths.append(contentsOf: candidates.map { ($0 as NSString).expandingTildeInPath })
        var seen: Set<String> = []
        for path in paths where seen.insert(path).inserted {
            if isExecutable(path) { return path }
        }
        return nil
    }

    private static let agyReaper = DispatchQueue(label: "elink.agy.reaper")

    private static func antigravityEmailFields(_ json: [String: Any]) -> [Any] {
        let command = json["command"] as? [String: Any]
        let data = command?["data"] as? [String: Any]
        return [json["email"], data?["email"], (data?["account"] as? [String: Any])?["email"]]
            .compactMap { $0 }
    }

    static func antigravityLoginEmail(_ data: Data) -> String? {
        let prefix = "Signed in as ", suffix = " (Google OAuth)."
        guard let line = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              line.hasPrefix(prefix), line.hasSuffix(suffix) else { return nil }
        let email = line.dropFirst(prefix.count).dropLast(suffix.count)
        return AccountCrypto.normalizedEmail(String(email))
    }

    private static func runAntigravityCLI(binary: String, arguments: [String], timeout: TimeInterval) -> Data? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        // agy login --status 未登录时以状态码 1 退出，提示写入 stderr。
        let checkingLogin = arguments == ["login", "--status"]
        process.standardError = checkingLogin ? output : FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }

        // 与 UpdateChecker.runCLI 一致：超时用 SIGKILL 保证管道必 EOF，避免卡死。
        let pid = process.processIdentifier
        let lock = NSLock()
        var reaped = false
        let killer = DispatchSource.makeTimerSource(queue: agyReaper)
        killer.schedule(deadline: .now() + timeout)
        killer.setEventHandler { lock.holding { if !reaped { kill(pid, SIGKILL) } } }
        killer.resume()

        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        lock.holding { reaped = true }
        killer.cancel()

        if process.terminationReason != .exit {
            Log.warning("agy \(arguments.joined(separator: " ")) timed out after \(Int(timeout))s", category: "usage")
            return nil
        }
        if checkingLogin, process.terminationStatus == 1, AntigravityLogin.isSignedOut(data) { return data }
        if process.terminationStatus != 0 {
            Log.warning("agy \(arguments.joined(separator: " ")) exited with status \(process.terminationStatus)", category: "usage")
            return nil
        }
        guard !data.isEmpty else { return nil }
        return data
    }

    /// 解析 `agy usage --json` 输出：`command.data.groups[].buckets[]` 每项自带
    /// `id`（`gemini-5h`、`gemini-weekly`、`3p-5h`、`3p-weekly`）、`remaining_fraction`、
    /// `reset_time` 与可选 `disabled`，归一化成 statusLine 同构字典复用解析逻辑。
    static func antigravityCLIUsage(
        _ json: [String: Any],
        fetchedAt: Date = Date(),
        now: Date = Date()
    ) -> ProviderUsage? {
        if let status = json["status"] as? String, status.uppercased() != "SUCCESS" {
            return nil
        }
        guard let command = json["command"] as? [String: Any],
              let data = command["data"] as? [String: Any],
              let groups = data["groups"] as? [[String: Any]] else {
            return nil
        }
        var quota: [String: Any] = [:]
        for group in groups {
            for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                guard let id = bucket["id"] as? String, !id.isEmpty else { continue }
                quota[id] = bucket
            }
        }
        guard !quota.isEmpty else { return nil }
        let usage = antigravityStatuslineGeminiUsage(["quota": quota], fetchedAt: fetchedAt, now: now)
        guard usage.primary.percent != nil
            || usage.weekly.percent != nil
            || !usage.scopedLimits.isEmpty else {
            return nil
        }
        let fields = antigravityEmailFields(json)
        let emails = fields.compactMap { ($0 as? String).flatMap(AccountCrypto.normalizedEmail) }
        var value = QuotaIdentity.bound(usage, source: "antigravity-live")
        if emails.count == fields.count, Set(emails).count == 1 {
            value.quotaOwnerID = QuotaIdentity.antigravity(email: emails.first)
            value.accountEmail = emails.first
        }
        let account = data["account"] as? [String: Any]
        let rawPlan = [
            json["plan_tier"], json["planTier"],
            data["plan_tier"], data["planTier"],
            account?["plan_tier"], account?["planTier"], account?["tier"],
        ].compactMap { $0 as? String }.first { UsagePlan.normalize($0) != nil }
        value.plan = UsagePlan.normalize(rawPlan)
        return value
    }

    /// 仅在两个来源都无法识别账号时保留旧的匿名回退行为。
    /// UsageWindow 不带时间，不能把旧缓存的窗口拼进 API 的快照。
    static func mergeGeminiFallback(live: ProviderUsage, stale: ProviderUsage?) -> ProviderUsage {
        guard let stale else { return live }
        guard !live.hasWindows else { return live }
        var usage = stale
        usage.isCached = true
        usage.error = live.error
        return usage
    }

    func fetchGeminiFromAPI(useEnvironment: Bool = true, forceRefresh: Bool = false) -> ProviderUsage? {
        let result = geminiCredentialsProvider()
        guard case let .success(creds) = result else {
            geminiAccessTokenCache = nil
            geminiCodeAssistCache = nil
            geminiCodeAssistBlockedUntil.removeAll()
            if case let .failure(error) = result {
                return QuotaIdentity.bound(ProviderUsage(error: error.localizedDescription), source: "gemini-unavailable")
            }
            return ProviderUsage()
        }
        let identity = creds.cacheIdentity
        let envProject = environmentGeminiProjectID(useEnvironment: useEnvironment)
        let fromEnvironment = envProject != nil
        let now = pollTime()
        let matchingCache: (identity: String, fromEnvironment: Bool, projectID: String?, plan: String?, fetchedAt: Date)? = {
            guard let cached = geminiCodeAssistCache,
                  cached.identity == identity,
                  cached.fromEnvironment == fromEnvironment else { return nil }
            return cached
        }()
        let freshCache: (identity: String, fromEnvironment: Bool, projectID: String?, plan: String?, fetchedAt: Date)? = {
            guard let cached = matchingCache, !forceRefresh else { return nil }
            let age = now.timeIntervalSince(cached.fetchedAt)
            guard age >= 0, age < Self.geminiCodeAssistTTL else { return nil }
            return cached
        }()
        var projectID: String? = envProject ?? matchingCache?.projectID
        var resolvedPlan: String?
        if let envProject {
            if let freshCache, freshCache.projectID == envProject {
                resolvedPlan = freshCache.plan
            }
        } else if let freshCache {
            projectID = freshCache.projectID
            resolvedPlan = freshCache.plan
        }
        var owner: String? { QuotaIdentity.account("gemini-code-assist", parts: [creds.quotaSubject, projectID]) }
        func attributed(_ usage: ProviderUsage) -> ProviderUsage {
            guard useEnvironment else { return usage } // Explicit file profiles retain their own binding.
            var value = automaticUsage(usage, source: "gemini-code-assist", credential: identity,
                                       localOwner: owner, requestScope: projectID)
            if let owner, value.quotaOwnerID == owner {
                value.accountEmail = creds.email
            }
            return value
        }
        guard let token = resolveGeminiAccessToken(creds, forceRefresh: forceRefresh) else {
            return attributed(ProviderUsage(error: CredentialError.expiredGeminiCredentials.localizedDescription))
        }
        if let envProject {
            if freshCache?.projectID != envProject {
                if let resp = loadGeminiCodeAssist(token: token, identity: identity, requestedProjectID: envProject, now: now) {
                    let acceptedPlan = (resp.projectID == nil || resp.projectID == envProject) ? resp.plan : nil
                    resolvedPlan = acceptedPlan
                    geminiCodeAssistCache = (
                        identity: identity,
                        fromEnvironment: true,
                        projectID: envProject,
                        plan: acceptedPlan,
                        fetchedAt: now
                    )
                }
            }
        } else if freshCache == nil {
            if let resp = loadGeminiCodeAssist(token: token, identity: identity, requestedProjectID: nil, now: now) {
                projectID = resp.projectID
                resolvedPlan = resp.plan
                if resp.projectID != nil || resp.plan != nil {
                    geminiCodeAssistCache = (
                        identity: identity,
                        fromEnvironment: false,
                        projectID: resp.projectID,
                        plan: resp.plan,
                        fetchedAt: now
                    )
                } else if geminiCodeAssistCache?.identity == identity {
                    geminiCodeAssistCache = nil
                }
            }
        }
        let outcome = requestHandler(Self.geminiQuotaRequest(token: token, projectID: projectID))
        if outcome?.status == 401, !forceRefresh {
            return fetchGeminiFromAPI(useEnvironment: useEnvironment, forceRefresh: true)
        }
        guard let outcome else {
            return attributed(ProviderUsage(error: tr("Gemini 用量请求失败", "Gemini usage request failed")))
        }
        if outcome.status == 401 {
            return attributed(ProviderUsage(error: CredentialError.expiredGeminiCredentials.localizedDescription))
        }
        // 个人账号可能没有 Code Assist 额度池。不要恢复旧窗口或发布错误行。
        if outcome.status == 403 {
            if useEnvironment, let cacheStore, !identity.isEmpty, let owner {
                let cacheID = Self.automaticCacheID(source: "gemini-code-assist", credential: identity, localOwner: owner)
                cacheStore.invalidateCachedUsage(provider: cacheID)
            }
            return nil
        }
        guard outcome.status == 200 else {
            noteRetryAfter(outcome)
            return attributed(ProviderUsage(
                error: tr("Gemini 用量 HTTP \(outcome.status)", "Gemini usage HTTP \(outcome.status)")
            ))
        }
        guard let json = try? JSONSerialization.jsonObject(with: outcome.data) as? [String: Any] else {
            return attributed(ProviderUsage(error: tr("Gemini 用量响应解析失败", "Failed to parse Gemini usage response")))
        }
        var usage = Self.geminiUsage(json, fetchedAt: Date())
        if usage.plan == nil {
            usage.plan = resolvedPlan
        }
        return attributed(usage)
    }

    static func cachedAntigravityPlan(
        forOwnerID ownerID: String,
        path: String = antigravityStatuslinePath,
        now: Date = Date(),
        maxAge: TimeInterval = 24 * 3600
    ) -> String? {
        cachedAntigravityPlanWithDate(
            forOwnerID: ownerID,
            path: path,
            now: now,
            maxAge: maxAge
        )?.plan
    }

    private static func cachedAntigravityPlanWithDate(
        forOwnerID ownerID: String,
        path: String = antigravityStatuslinePath,
        now: Date = Date(),
        maxAge: TimeInterval = 24 * 3600
    ) -> (plan: String, modified: Date)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attrs[.modificationDate] as? Date,
              modified <= now,
              now.timeIntervalSince(modified) <= maxAge,
              let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = (json["email"] as? String).flatMap(AccountCrypto.normalizedEmail),
              QuotaIdentity.antigravity(email: email) == ownerID,
              let plan = UsagePlan.normalize((json["plan_tier"] as? String) ?? (json["planTier"] as? String)) else {
            return nil
        }
        return (plan, modified)
    }

    static var antigravityStatuslinePath: String {
        ("~/.cache/statusline/antigravity.json" as NSString).expandingTildeInPath
    }

    /// statusLine 缓存在这个时长内视为新鲜。
    static let antigravityCacheFreshness: TimeInterval = 10 * 60

    static func cachedAntigravityGeminiUsage(
        path: String = antigravityStatuslinePath,
        now: Date = Date()
    ) -> (usage: ProviderUsage, fresh: Bool)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attrs[.modificationDate] as? Date,
              modified <= now,
              let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let usage = antigravityStatuslineGeminiUsage(json, fetchedAt: modified, now: now)
        guard usage.primary.percent != nil || usage.weekly.percent != nil else { return nil }
        let hasReset = usage.primary.resetAt != nil || usage.weekly.resetAt != nil
        let age = now.timeIntervalSince(modified)
        if !hasReset && age > 6 * 3600 { return nil }
        let email = (json["email"] as? String).flatMap(AccountCrypto.normalizedEmail)
        var value = QuotaIdentity.bound(usage, source: "antigravity-statusline",
                                        ownerID: QuotaIdentity.antigravity(email: email))
        if value.quotaOwnerID != nil { value.accountEmail = email }
        return (value, age <= antigravityCacheFreshness)
    }

    /// 解析 Antigravity CLI `statusLine` 管道输出的 JSON：
    /// `quota` 字典映射 bucket ID（如 `gemini-5h`、`gemini-weekly`）到
    /// `{ remaining_fraction, reset_time, reset_in_seconds }`。
    static func antigravityStatuslineGeminiUsage(
        _ json: [String: Any],
        fetchedAt: Date = Date(),
        now: Date = Date()
    ) -> ProviderUsage {
        guard let quota = json["quota"] as? [String: Any] else { return ProviderUsage() }
        var primaryWindows: [UsageWindow] = []
        var weeklyWindows: [UsageWindow] = []
        var scopedLimits: [ScopedLimit] = []

        for key in quota.keys.sorted() {
            let lower = key.lowercased()
            // 只取 Gemini 自己的 bucket（3p-5h / 3p-weekly 在下面单独处理）
            guard lower.contains("gemini") else { continue }
            guard let entry = quota[key] as? [String: Any] else { continue }
            if entry["disabled"] as? Bool == true { continue }
            guard let remaining = flexibleDouble(entry["remaining_fraction"])
                ?? flexibleDouble(entry["remainingFraction"]) else { continue }
            let clampedRemaining = min(1.0, max(0.0, remaining))
            let usedPercent = min(100.0, max(0.0, (1.0 - clampedRemaining) * 100.0))

            var resetAt = (entry["reset_time"] as? String).flatMap(Self.isoDate)
                ?? (entry["resetTime"] as? String).flatMap(Self.isoDate)
            let resetInSeconds = flexibleDouble(entry["reset_in_seconds"])
                ?? flexibleDouble(entry["resetInSeconds"])
            if resetAt == nil, let seconds = resetInSeconds, seconds > 0 {
                resetAt = fetchedAt.addingTimeInterval(seconds)
            }
            var window = UsageWindow(
                percent: usedPercent,
                resetMinutes: resetAt.flatMap {
                    Self.remainingMinutes(untilEpoch: $0.timeIntervalSince1970, now: now)
                },
                resetAt: resetAt
            ).discardingIfExpired(at: now)
            // 没用过的窗口 agy 报 remaining 1、reset_time 1970（零值时间）：显示 0%、
            // 无活跃窗口，避免换到未用过的新账号时被 keepLastGood 沿用旧账号配额。
            if clampedRemaining == 1, window.percent == nil,
               resetAt.map({ $0.timeIntervalSince1970 <= 0 }) ?? false {
                window = UsageWindow(percent: 0)
            }
            guard window.percent != nil else { continue }

            let isWeekly: Bool
            if lower.contains("week") || lower.contains("7d") || lower.contains("seven_day") {
                isWeekly = true
            } else if lower.contains("5h") || lower.contains("5_hour") || lower.contains("five_hour") {
                isWeekly = false
            } else if let resetAt {
                isWeekly = resetAt.timeIntervalSince(now) > 26 * 3600
            } else if let seconds = resetInSeconds {
                isWeekly = seconds > 26 * 3600
            } else {
                isWeekly = false
            }

            if isWeekly {
                weeklyWindows.append(window)
            } else {
                primaryWindows.append(window)
            }

            // 特定模型子限额写入 scopedLimits（通用 gemini-5h / gemini-weekly 不重复列出）
            if lower != "gemini-5h" && lower != "gemini-weekly" {
                scopedLimits.append(ScopedLimit(id: key, title: key, window: window))
            }
        }

        // Claude / GPT 等第三方模型在 Antigravity 里共用 `3p-*` 这一池额度，和
        // Gemini 分开计；挂在 Gemini 卡片的 scopedLimits 下，不参与 primary / weekly。
        for (key, title) in [("3p-5h", tr("Claude/GPT 5 小时", "Claude/GPT 5h")),
                             ("3p-weekly", tr("Claude/GPT 7 天", "Claude/GPT 7d"))] {
            guard let entry = quota[key] as? [String: Any],
                  entry["disabled"] as? Bool != true,
                  let remaining = flexibleDouble(entry["remaining_fraction"])
                      ?? flexibleDouble(entry["remainingFraction"]) else { continue }
            let clampedRemaining = min(1.0, max(0.0, remaining))
            let resetAt = (entry["reset_time"] as? String).flatMap(Self.isoDate)
                ?? (entry["resetTime"] as? String).flatMap(Self.isoDate)
            var window = UsageWindow(
                percent: (1.0 - clampedRemaining) * 100.0,
                resetMinutes: resetAt.flatMap {
                    Self.remainingMinutes(untilEpoch: $0.timeIntervalSince1970, now: now)
                },
                resetAt: resetAt
            ).discardingIfExpired(at: now)
            // 没用过的窗口 agy 报 remaining 1、reset_time 1970：显示 0%、无活跃窗口，
            // 而不是当成过期窗口整行藏掉。
            if clampedRemaining == 1, window.percent == nil {
                window = UsageWindow(percent: 0)
            }
            guard window.percent != nil else { continue }
            scopedLimits.append(ScopedLimit(id: key, title: title, window: window))
        }

        func pickWorst(_ windows: [UsageWindow]) -> UsageWindow {
            windows.max { lhs, rhs in
                let lp = lhs.percent ?? -1
                let rp = rhs.percent ?? -1
                if lp != rp { return lp < rp }
                let lr = lhs.resetAt ?? .distantFuture
                let rr = rhs.resetAt ?? .distantFuture
                return lr > rr
            } ?? UsageWindow()
        }

        return ProviderUsage(
            primary: pickWorst(primaryWindows),
            weekly: pickWorst(weeklyWindows),
            scopedLimits: scopedLimits,
            plan: UsagePlan.normalize((json["plan_tier"] as? String) ?? (json["planTier"] as? String)),
            primaryIsFiveHour: true,
            fetchedAt: fetchedAt,
            isCached: false
        )
    }

    static func geminiQuotaRequest(token: String, projectID: String?) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(geminiCodeAssistBaseURL):retrieveUserQuota")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let body: [String: Any] = projectID.map { ["project": $0] } ?? [:]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// 解析 Gemini Code Assist `retrieveUserQuota` 响应。
    ///
    /// 每个 bucket 携带 `modelId`、`remainingFraction`、`resetTime`，可能还带
    /// `window`/`duration`/`limitWindowSeconds`。按窗口时长拆成 5 小时（`primary`）
    /// 与周（`weekly`）两类：显式标了周窗口或 `resetTime - now > 26h` 归入 `weekly`，
    /// 其余归入 `primary`。多模型（Pro / Flash / Flash Lite）的独立额度写入
    /// `scopedLimits`，主窗口取最紧张的那个 bucket；缺少的窗口保持 nil，绝不伪造 0%。
    static func geminiUsage(_ json: [String: Any],
                            fetchedAt: Date = Date(),
                            now: Date = Date()) -> ProviderUsage {
        let rawBuckets = (json["buckets"] as? [[String: Any]])
            ?? (json["quotas"] as? [[String: Any]])
            ?? []

        struct ParsedBucket {
            let groupID: String
            let title: String
            let isWeekly: Bool
            let window: UsageWindow
        }

        var parsed: [ParsedBucket] = []
        for bucket in rawBuckets {
            guard let remaining = flexibleDouble(bucket["remainingFraction"]) else { continue }
            let clampedRemaining = min(1.0, max(0.0, remaining))
            let usedPercent = min(100.0, max(0.0, (1.0 - clampedRemaining) * 100.0))
            let resetAt = (bucket["resetTime"] as? String).flatMap(Self.isoDate)
            let window = UsageWindow(
                percent: usedPercent,
                resetMinutes: resetAt.flatMap {
                    Self.remainingMinutes(untilEpoch: $0.timeIntervalSince1970, now: now)
                },
                resetAt: resetAt
            ).discardingIfExpired(at: now)
            guard window.percent != nil else { continue }

            let modelID = ((bucket["modelId"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isWeekly = isGeminiWeeklyBucket(bucket, resetAt: resetAt, now: now)
            let (groupID, title) = geminiTierGroup(modelID: modelID)
            parsed.append(ParsedBucket(
                groupID: groupID,
                title: title,
                isWeekly: isWeekly,
                window: window
            ))
        }

        func pickWorst(_ windows: [UsageWindow]) -> UsageWindow {
            windows.max { lhs, rhs in
                let lp = lhs.percent ?? -1
                let rp = rhs.percent ?? -1
                if lp != rp { return lp < rp }
                let lr = lhs.resetAt ?? .distantFuture
                let rr = rhs.resetAt ?? .distantFuture
                return lr > rr
            } ?? UsageWindow()
        }

        let primary = pickWorst(parsed.filter { !$0.isWeekly }.map(\.window))
        let weekly = pickWorst(parsed.filter { $0.isWeekly }.map(\.window))

        // 按模型分层聚合，保留最紧张的窗口作为 scopedLimits
        var grouped: [String: (title: String, isWeekly: Bool, window: UsageWindow)] = [:]
        var order: [String] = []
        for item in parsed where !item.groupID.isEmpty {
            let key = "\(item.groupID):\(item.isWeekly ? "w" : "p")"
            if let existing = grouped[key] {
                if (item.window.percent ?? -1) > (existing.window.percent ?? -1) {
                    grouped[key] = (item.title, item.isWeekly, item.window)
                }
            } else {
                order.append(key)
                grouped[key] = (item.title, item.isWeekly, item.window)
            }
        }
        var scopedLimits: [ScopedLimit] = []
        if order.count > 1 {
            for key in order {
                guard let entry = grouped[key] else { continue }
                let suffix = entry.isWeekly ? " weekly" : ""
                scopedLimits.append(ScopedLimit(
                    id: key,
                    title: entry.title + suffix,
                    window: entry.window
                ))
            }
        }

        return ProviderUsage(
            primary: primary,
            weekly: weekly,
            scopedLimits: scopedLimits,
            primaryIsFiveHour: false,
            fetchedAt: fetchedAt
        )
    }

    private static func isGeminiWeeklyBucket(_ bucket: [String: Any],
                                             resetAt: Date?,
                                             now: Date) -> Bool {
        if let seconds = flexibleDouble(bucket["limitWindowSeconds"])
            ?? flexibleDouble(bucket["limit_window_seconds"])
            ?? flexibleDouble(bucket["windowSeconds"]) {
            return seconds > 24 * 3600
        }
        for key in ["window", "duration", "quotaWindow", "windowType", "period"] {
            if let text = (bucket[key] as? String)?.lowercased() {
                if text.contains("week") || text.contains("7d") || text.contains("seven_day")
                    || text.contains("168h") {
                    return true
                }
                if text.contains("5h") || text.contains("5_hour") || text.contains("five_hour")
                    || text.contains("daily") || text.contains("24h") {
                    return false
                }
            }
        }
        if let resetAt {
            return resetAt.timeIntervalSince(now) > 26 * 3600
        }
        return false
    }

    private static func geminiTierGroup(modelID: String) -> (id: String, title: String) {
        let lower = modelID.lowercased()
        if lower.isEmpty { return ("", "") }
        if lower.contains("flash-lite") || lower.contains("flash_lite") {
            return ("flash-lite", "Flash Lite")
        }
        if lower.contains("flash") {
            return ("flash", "Flash")
        }
        if lower.contains("pro") {
            return ("pro", "Pro")
        }
        let cleaned = modelID.hasPrefix("gemini-") ? String(modelID.dropFirst("gemini-".count)) : modelID
        return (lower, cleaned)
    }

    private static func defaultClaudeCredential() -> Result<ClaudeCredential, CredentialError> {
        let elinkToken: String?
        do {
            elinkToken = try ElinkClaudeTokenStore.shared.token()
        } catch {
            return .failure(.elinkClaudeCredential(error.localizedDescription))
        }
        let environmentToken = ProcessInfo.processInfo.environment["CLAUDE_CODE_OAUTH_TOKEN"]
        // ~/.claude/.credentials.json 可能是过期的遗留文件，而 Claude Code 在
        // macOS 上刷新的是 Keychain 条目。只有文件里的 token 仍然有效时才用它，
        // 否则继续回落到 Keychain，否则用量接口会一直 401 直到被限流。
        let file = ("~/.claude/.credentials.json" as NSString).expandingTildeInPath
        return selectClaudeCredential(
            elinkToken: elinkToken,
            environmentToken: environmentToken,
            fileData: FileManager.default.contents(atPath: file),
            keychainData: claudeKeychainData,
            shellToken: loginShellClaudeToken
        )
    }

    static func claudeToken(
        elinkToken: String? = nil,
        environmentToken: String?,
        fileData: Data?,
        keychainData: () -> Result<Data, CredentialError>,
        shellToken: () -> String?
    ) -> Result<String, CredentialError> {
        selectClaudeCredential(elinkToken: elinkToken, environmentToken: environmentToken,
                               fileData: fileData, keychainData: keychainData,
                               shellToken: shellToken).map(\.token)
    }

    private static func selectClaudeCredential(
        elinkToken: String? = nil,
        environmentToken: String?,
        fileData: Data?,
        keychainData: () -> Result<Data, CredentialError>,
        shellToken: () -> String?
    ) -> Result<ClaudeCredential, CredentialError> {
        if let elinkToken, !elinkToken.isEmpty {
            return .success(ClaudeCredential(token: elinkToken, expiresAt: nil))
        }
        if let environmentToken, !environmentToken.isEmpty {
            return .success(ClaudeCredential(token: environmentToken, expiresAt: nil))
        }

        var sawExpiredCredential = false
        func usableToken(from data: Data?) -> ClaudeCredential? {
            guard let data, let credential = claudeCredential(data) else { return nil }
            guard credential.isValid() else {
                sawExpiredCredential = true
                return nil
            }
            return credential
        }

        if let token = usableToken(from: fileData) { return .success(token) }

        switch keychainData() {
        case let .success(data):
            if let token = usableToken(from: data) { return .success(token) }
        case let .failure(error):
            if let token = shellToken() { return .success(ClaudeCredential(token: token, expiresAt: nil)) }
            return .failure(sawExpiredCredential ? .expiredClaudeCredentials : error)
        }

        // 已知过期的 token 不值得再发一次请求：401 之后的重试会被限流，而 429
        // 的退避最长能拖到一小时，面板只能一直显示 statusline 缓存。
        if let token = shellToken() { return .success(ClaudeCredential(token: token, expiresAt: nil)) }
        return .failure(sawExpiredCredential ? .expiredClaudeCredentials : .invalidClaudeCredentials)
    }

    /// 委托刷新的成功判据。只看 Keychain：claude 刷新后写回的就是这一项，而走
    /// 完整的 token 解析链会顺带起一个登录 shell（最长 10 秒），不能放进轮询里。
    static func claudeKeychainCredentialIsValid(now: Date = Date()) -> Bool {
        guard case let .success(data) = claudeKeychainData(),
              let credential = claudeCredential(data) else { return false }
        return credential.isValid(at: now)
    }

    static func claudeKeychainData() -> Result<Data, CredentialError> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let output = Pipe(); process.standardOutput = output; process.standardError = Pipe()
        guard (try? process.run()) != nil else {
            return .failure(.claudeKeychainUnavailable)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            return .failure(.claudeKeychain(process.terminationStatus))
        }
        return .success(output.fileHandleForReading.readDataToEndOfFile())
    }

    struct ClaudeCredential {
        let token: String
        let expiresAt: Date?
        var quotaOwnerID: String? = nil
        var plan: String? = nil

        /// 缺少 `expiresAt` 时视为有效——旧格式没有该字段，不能因此丢弃唯一的
        /// 凭据。预留 60 秒余量，避免卡在过期边界上白费一轮请求。
        func isValid(at now: Date = Date()) -> Bool {
            guard let expiresAt else { return true }
            return expiresAt.timeIntervalSince(now) > 60
        }
    }

    static func claudeCredential(_ data: Data) -> ClaudeCredential? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String,
              !token.isEmpty else { return nil }
        let expiresAt: Date?
        if let rawExpiresAt = oauth["expiresAt"] {
            guard let milliseconds = rawExpiresAt as? NSNumber else { return nil }
            expiresAt = Date(timeIntervalSince1970: milliseconds.doubleValue / 1000)
        } else {
            expiresAt = nil
        }
        let plan = UsagePlan.normalize(
            oauth["subscriptionType"] as? String,
            rateLimitTier: oauth["rateLimitTier"] as? String
        )
        return ClaudeCredential(token: token, expiresAt: expiresAt,
                                quotaOwnerID: QuotaIdentity.account("claude-oauth",
                                    parts: [oauth["accountUuid"] as? String,
                                            oauth["organizationUuid"] as? String]),
                                plan: plan)
    }

    // The menu-bar app launched via LaunchAgent does not inherit shell
    // exports, so CLAUDE_CODE_OAUTH_TOKEN set in ~/.zshrc must be resolved
    // through an interactive login shell.
    private static func loginShellClaudeToken() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lic", "printf 'ELINK_TOKEN<%s>' \"$CLAUDE_CODE_OAUTH_TOKEN\""]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning && Date() < deadline { usleep(100_000) }
        if process.isRunning {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0,
              let text = String(data: output.fileHandleForReading.readDataToEndOfFile(),
                                encoding: .utf8) else { return nil }
        return claudeTokenFromShellOutput(text)
    }

    static func claudeTokenFromShellOutput(_ text: String) -> String? {
        guard let start = text.range(of: "ELINK_TOKEN<"),
              let end = text.range(of: ">", range: start.upperBound..<text.endIndex) else {
            return nil
        }
        let token = String(text[start.upperBound..<end.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    private static func codexCredentials() -> Result<(token: String, account: String?), CredentialError> {
        let file = ("~/.codex/auth.json" as NSString).expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: file) else {
            return .failure(.missingCodexFile)
        }
        return codexCredentials(fileData: data)
    }

    /// access_token 是带 `exp` 的 JWT，实测有效期十天，由 codex CLI 自己续期。
    /// 十天没开过 codex 它就死了，而把一个已知过期的 token 发出去只会换回 401：
    /// 白费一轮请求，还把「凭据过期」说成「用量接口出错」。这里提前认出来，
    /// 面板同时回落到会话日志里的窗口。
    static func codexCredentials(fileData: Data,
                                 now: Date = Date()) -> Result<(token: String, account: String?),
                                                               CredentialError> {
        guard let json = try? JSONSerialization.jsonObject(with: fileData) as? [String: Any],
              let tokens = json["tokens"] as? [String: Any],
              let token = tokens["access_token"] as? String,
              !token.isEmpty else { return .failure(.invalidCodexCredentials) }
        guard jwtIsUsable(token, at: now) else { return .failure(.expiredCodexCredentials) }
        var account = tokens["account_id"] as? String
        if account == nil, let jwt = tokens["id_token"] as? String { account = accountID(jwt: jwt) }
        return .success((token, account))
    }

    /// 没有 `exp` 的 token 视为有效——不是每个签发方都放这个字段，不能因为读不到
    /// 就丢掉唯一的凭据。留 60 秒余量，避免卡在过期边界上白发一轮。
    static func jwtIsUsable(_ jwt: String, at now: Date = Date()) -> Bool {
        guard let expiry = (jwtClaims(jwt)?["exp"] as? NSNumber)?.doubleValue else { return true }
        return expiry - now.timeIntervalSince1970 > 60
    }

    static func accountID(jwt: String) -> String? {
        guard let auth = jwtClaims(jwt)?["https://api.openai.com/auth"] as? [String: Any] else {
            return nil
        }
        return auth["chatgpt_account_id"] as? String
    }

    /// JWT 的 payload 段，base64url 解码，不验签——这里只读自己写下的声明，
    /// 验签需要公钥而我们并不用它来授权任何事。
    static func jwtClaims(_ jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".")
        guard parts.count > 1 else { return nil }
        var value = String(parts[1]).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while value.count % 4 != 0 { value += "=" }
        guard let data = Data(base64Encoded: value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func isoWindow(_ value: Any?, now: Date = Date()) -> UsageWindow {
        guard let object = value as? [String: Any] else { return UsageWindow() }
        let percent = (object["utilization"] as? NSNumber)?.doubleValue
        let resetAt = (object["resets_at"] as? String).flatMap(Self.isoDate)
        return UsageWindow(
            percent: percent,
            resetMinutes: resetAt.flatMap {
                Self.remainingMinutes(untilEpoch: $0.timeIntervalSince1970, now: now)
            },
            resetAt: resetAt
        ).discardingIfExpired(at: now)
    }

    private static func epochWindow(_ value: Any?, now: Date = Date()) -> UsageWindow {
        guard let object = value as? [String: Any] else { return UsageWindow() }
        let percent = (object["used_percent"] as? NSNumber)?.doubleValue
        // 未启用的窗口返回完整周期，reset_at 会随每次请求后移，不是真正的重置时间。
        if percent == 0,
           let duration = (object["limit_window_seconds"] as? NSNumber)?.doubleValue, duration > 0,
           let remaining = (object["reset_after_seconds"] as? NSNumber)?.doubleValue,
           remaining >= duration {
            return UsageWindow(percent: percent)
        }
        let resetAt = (object["reset_at"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue)
        }
        return UsageWindow(
            percent: percent,
            resetMinutes: resetAt.flatMap {
                Self.remainingMinutes(untilEpoch: $0.timeIntervalSince1970, now: now)
            },
            resetAt: resetAt
        ).discardingIfExpired(at: now)
    }

    static func isoDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    struct HTTPOutcome {
        let data: Data
        let status: Int
        let retryAfter: TimeInterval?
    }

    private static func request(_ request: URLRequest) -> HTTPOutcome? {
        let semaphore = DispatchSemaphore(value: 0)
        var result: HTTPOutcome?
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if let data, let response = response as? HTTPURLResponse {
                result = HTTPOutcome(
                    data: data,
                    status: response.statusCode,
                    retryAfter: retryAfterSeconds(response.value(forHTTPHeaderField: "Retry-After"))
                )
            }
            semaphore.signal()
        }.resume()
        semaphore.wait()
        return result
    }

    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    /// RFC 7231 允许 `Retry-After` 是秒数或 HTTP-date，两种都接受。
    /// 解析不出来返回 nil，退回调用方的默认退避，绝不当作 0 立即重试。
    static func retryAfterSeconds(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let seconds = TimeInterval(raw) { return seconds > 0 ? seconds : nil }
        guard let date = httpDate.date(from: raw) else { return nil }
        let delta = date.timeIntervalSince(now)
        return delta > 0 ? delta : nil
    }

    /// 服务端说了等多久就等多久。此前这里硬编码 300 秒，而实测响应头是
    /// `Retry-After: 414` —— 配合 120 秒 timer 得到的 360 秒重试间隔永远落在
    /// 限流窗口内，跨越两天 25 次请求无一成功，且失败本身又把窗口顺延，
    /// 靠自己走不出来。加 5 秒余量避开边界抖动；封顶 1 小时，免得服务端给出
    /// 一个超长值把刷新彻底饿死。
    static func backoffInterval(retryAfter: TimeInterval?, rateLimited: Bool) -> TimeInterval {
        guard let retryAfter else { return rateLimited ? 300 : 60 }
        return min(max(retryAfter + 5, 60), 3600)
    }
}

extension NSLock {
    func holding<T>(_ body: () throws -> T) rethrows -> T {
        lock(); defer { unlock() }; return try body()
    }
}
