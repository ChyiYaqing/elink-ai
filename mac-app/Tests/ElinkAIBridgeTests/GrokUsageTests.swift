import XCTest
@testable import ElinkAIBridge

final class GrokUsageTests: XCTestCase {
    private var home: URL!
    private lazy var planResponse = ok(#"{"planInfo":{"planName":"Premium"}}"#)

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("grok-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }

    private func iso(_ offset: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: Date().addingTimeInterval(offset))
    }

    private func write(_ text: String, to path: String) throws {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func signIn(expiresIn: TimeInterval, issuer: String = "https://auth.x.ai") throws {
        try write(#"{"x":{"key":"tok","oidc_issuer":"\#(issuer)","user_id":"u-1","email":"me@example.com","expires_at":"\#(iso(expiresIn))"}}"#,
                  to: "auth.json")
    }

    private func config(_ percent: String, end: TimeInterval = 86_400, type: String = "WEEKLY") -> String {
        #"{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_\#(type)","end":"\#(iso(end))"}\#(percent)}"#
    }

    private func log(_ percent: Double, age: TimeInterval, end: TimeInterval = 86_400, user: String? = "u-1") -> String {
        (user.map { #"{"ctx":{"user_id":"\#($0)"}}"# + "\n" } ?? "") + #"{"ts":"\#(iso(-age))","msg":"billing: fetched credits config","ctx":{"config":\#(config(",\"creditUsagePercent\":\(percent)", end: end)),"subscriptionTier":"SuperGrok"}}"# + "\n"
    }

    private func fetch(_ response: UsageFetcher.HTTPOutcome?) -> (usage: ProviderUsage?, requests: [URLRequest], status: AgentStatus) {
        let (fetcher, requests) = makeFetcher { response }
        refresh(fetcher)
        let status = StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot()).grok
        return (fetcher.grok, requests(), status)
    }

    private func refresh(_ fetcher: UsageFetcher, force: Bool = true) {
        let done = expectation(description: "refresh")
        fetcher.refresh(force: force) { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    private func makeFetcher(now: @escaping () -> Date = Date.init,
                             _ response: @escaping () -> UsageFetcher.HTTPOutcome?) -> (UsageFetcher, () -> [URLRequest]) {
        let lock = NSLock()
        var requests: [URLRequest] = []
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeRefresher: { _ in false },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: "/nonexistent",
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: "/nonexistent",
            antigravityUsageProvider: { nil },
            grokHome: home,
            pollTime: now,
            requestHandler: { request in
                guard ["cli-chat-proxy.grok.com", "api2.cursor.sh"].contains(request.url?.host) else { return nil }
                lock.holding { requests.append(request) }
                switch request.url?.lastPathComponent {
                case "GetPlanInfo": return self.planResponse
                case "GetMe": return self.ok(#"{"email":"me@example.com"}"#)
                default: return response()
                }
            }
        )
        return (fetcher, { lock.holding { requests } })
    }

    private func ok(_ body: String) -> UsageFetcher.HTTPOutcome {
        .init(data: Data(body.utf8), status: 200, retryAfter: nil)
    }

    func testLiveQuotaUsesAPIPercentAndLoggedPlan() throws {
        try signIn(expiresIn: 3600)
        try write(log(9, age: 600) + #"{"msg":"other"}"# + "\n", to: "logs/unified.jsonl")
        let result = fetch(ok(#"{"config":\#(config(#","creditUsagePercent":12.5"#))}"#))
        XCTAssertEqual(result.requests.count, 1)
        XCTAssertEqual(result.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertEqual(result.usage?.weekly.percent, 12.5)
        XCTAssertEqual(result.usage?.plan, "SuperGrok")
        XCTAssertEqual(result.usage?.isCached, false)
        XCTAssertNil(result.usage?.error)
        XCTAssertNil(result.usage?.primary.percent)
        XCTAssertEqual(result.status.accounts?.first?.email, "me@example.com")
        XCTAssertEqual(result.status.highestWeeklyPercent, 12.5)
    }

    func testCursorLoginInTheSameFileIsNeverSentToXAI() throws {
        try write(#"{"cursor::session":{"key":"cursor-tok","oidc_issuer":"https://cursor.com","user_id":"c-1"},"https://auth.x.ai::id":{"key":"xai-tok","oidc_issuer":"https://auth.x.ai","user_id":"u-1"}}"#,
                  to: "auth.json")
        let result = fetch(ok(#"{"config":\#(config(""))}"#))
        XCTAssertEqual(result.requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer xai-tok"])
    }

    private func signInWithCursor(expiresIn: TimeInterval) throws {
        try write(#"{"cursor::session":{"key":"cursor-tok","oidc_issuer":"https://cursor.com","user_id":"google-oauth2|user_1","expires_at":"\#(iso(expiresIn))"},"https://auth.x.ai::id":{"key":"xai-tok","oidc_issuer":"https://auth.x.ai","user_id":"u-1","expires_at":"\#(iso(-60))"}}"#,
                  to: "auth.json")
    }

    private func cursorUsage(_ plan: String, days: Double = 7, endsIn: Double = 86_400) -> String {
        let end = Date().timeIntervalSince1970 + endsIn
        return #"{"billingCycleStart":"\#(Int((end - days * 86_400) * 1000))","billingCycleEnd":"\#(Int(end * 1000))"\#(plan)}"#
    }

    func testCursorLoginSuppliesQuotaOnceXAILoginExpires() throws {
        try signInWithCursor(expiresIn: 3600)
        var response = ok(cursorUsage(#","planUsage":{"totalPercentUsed":14.5}"#)) as UsageFetcher.HTTPOutcome?
        let (fetcher, requests) = makeFetcher { response }
        refresh(fetcher)
        XCTAssertEqual(Set(requests().map { $0.url?.host }), ["api2.cursor.sh"])
        XCTAssertEqual(Set(requests().map { $0.value(forHTTPHeaderField: "Authorization") }), ["Bearer cursor-tok"])
        XCTAssertEqual(fetcher.grok?.weekly.percent, 14.5)
        XCTAssertEqual(fetcher.grok?.plan, "Premium")
        XCTAssertEqual(fetcher.grok?.accountEmail, "me@example.com")
        XCTAssertNil(fetcher.grok?.error)

        response = nil
        refresh(fetcher)
        XCTAssertEqual(fetcher.grok?.weekly.percent, 14.5)
        XCTAssertEqual(fetcher.grok?.plan, "Premium")
        XCTAssertEqual(fetcher.grok?.accountEmail, "me@example.com")
        XCTAssertEqual(fetcher.grok?.isCached, true)
        XCTAssertNotNil(fetcher.grok?.error)
        XCTAssertEqual(requests().filter { $0.url?.lastPathComponent == "GetMe" }.count, 1, "邮箱查到后不再重复请求")
    }

    func testCursorQuotaShapes() throws {
        try signInWithCursor(expiresIn: 3600)
        XCTAssertEqual(fetch(ok(cursorUsage(#","planUsage":{}"#))).usage?.weekly.percent, 0, "没用过时接口省略百分比")
        let monthly = try XCTUnwrap(fetch(ok(cursorUsage(#","planUsage":{"totalPercentUsed":3}"#, days: 30))).usage)
        XCTAssertNil(monthly.weekly.percent)
        XCTAssertEqual(monthly.scopedLimits.first?.window.percent, 3)
        for bad in ["", #","planUsage":{"totalPercentUsed":1e30}"#, #","planUsage":{"totalPercentUsed":"7"}"#] {
            let usage = try XCTUnwrap(fetch(ok(cursorUsage(bad))).usage)
            XCTAssertNil(usage.weekly.percent, bad)
            XCTAssertNotNil(usage.error, bad)
        }
    }

    func testRejectedXAILoginFallsBackToCursorInTheSameRefresh() throws {
        try write(#"{"a":{"key":"cursor-tok","oidc_issuer":"https://cursor.com","user_id":"c-1","email":""},"b":{"key":"xai-tok","oidc_issuer":"https://auth.x.ai","user_id":"u-1"}}"#,
                  to: "auth.json")
        var responses = [UsageFetcher.HTTPOutcome(data: Data(), status: 401, retryAfter: nil),
                         ok(cursorUsage(#","planUsage":{"totalPercentUsed":5}"#))]
        let (fetcher, requests) = makeFetcher { responses.removeFirst() }
        refresh(fetcher)
        XCTAssertEqual(requests().prefix(2).map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer xai-tok", "Bearer cursor-tok"])
        XCTAssertEqual(fetcher.grok?.weekly.percent, 5)
        XCTAssertEqual(fetcher.grok?.accountEmail, "me@example.com", "登录文件里的空邮箱不能挡住查询")
        XCTAssertNil(fetcher.grok?.error)
    }

    func testFailedFallbackKeepsQuotaOfTheRejectedLogin() throws {
        // 用户 ID 相同也不能当成同一个账号
        try write(#"{"a":{"key":"cursor-tok","oidc_issuer":"https://cursor.com","user_id":"u-1"},"b":{"key":"xai-tok","oidc_issuer":"https://auth.x.ai","user_id":"u-1","email":"xai@example.com"}}"#,
                  to: "auth.json")
        try write(log(4, age: 600), to: "logs/unified.jsonl")
        var responses = [UsageFetcher.HTTPOutcome(data: Data(), status: 401, retryAfter: nil),
                         .init(data: Data(), status: 500, retryAfter: nil),
                         .init(data: Data(), status: 401, retryAfter: nil),
                         ok(cursorUsage(#","planUsage":{"totalPercentUsed":5}"#))]
        let (fetcher, _) = makeFetcher { responses.removeFirst() }
        refresh(fetcher)
        XCTAssertEqual(fetcher.grok?.weekly.percent, 4)
        XCTAssertEqual(fetcher.grok?.accountEmail, "xai@example.com")
        XCTAssertTrue(try XCTUnwrap(fetcher.grok?.error).contains("500"))
        refresh(fetcher)
        XCTAssertEqual(fetcher.grok?.weekly.percent, 5)
        XCTAssertEqual(fetcher.grok?.plan, "Premium")
        XCTAssertEqual(fetcher.grok?.accountEmail, "me@example.com")
    }

    func testRateLimitOfOneLoginDoesNotHoldBackTheOther() throws {
        try signIn(expiresIn: 3600)
        var response = UsageFetcher.HTTPOutcome(data: Data(), status: 429, retryAfter: 1200)
        var now = Date()
        let (fetcher, _) = makeFetcher(now: { now }) { response }
        refresh(fetcher)
        now += 600
        try signInWithCursor(expiresIn: 3600)
        response = ok(cursorUsage(#","planUsage":{"totalPercentUsed":5}"#))
        refresh(fetcher, force: false)
        XCTAssertEqual(fetcher.grok?.weekly.percent, 5)
    }

    func testRateLimitedPlanLookupKeepsQuotaAndStopsCalling() throws {
        try signInWithCursor(expiresIn: 3600)
        planResponse = .init(data: Data(), status: 429, retryAfter: 1200)
        var now = Date()
        let (fetcher, requests) = makeFetcher(now: { now }) { self.ok(self.cursorUsage(#","planUsage":{"totalPercentUsed":5}"#)) }
        refresh(fetcher)
        XCTAssertEqual(requests().count, 2, "被限流后不再查邮箱")
        XCTAssertEqual(fetcher.grok?.weekly.percent, 5)
        XCTAssertNil(fetcher.grok?.error)
        now += 600
        refresh(fetcher, force: false)
        XCTAssertEqual(requests().count, 2)
        XCTAssertEqual(fetcher.grok?.weekly.percent, 5)
        now += 1200
        refresh(fetcher, force: false)
        XCTAssertEqual(requests().count, 4, "等待结束后恢复查询")
    }

    func testFinishedCursorPeriodKeepsCachedQuota() throws {
        try signInWithCursor(expiresIn: 3600)
        var response = ok(cursorUsage(#","planUsage":{"totalPercentUsed":5}"#))
        let (fetcher, _) = makeFetcher { response }
        refresh(fetcher)
        for bad in [cursorUsage(#","planUsage":{}"#, endsIn: -60),
                    cursorUsage(#","planUsage":{}"#, days: 20_000),
                    #"{"billingCycleStart":"0","billingCycleEnd":"1e300","planUsage":{}}"#,
                    #"{"billingCycleStart":"0","billingCycleEnd":"inf","planUsage":{}}"#] {
            response = ok(bad)
            refresh(fetcher)
            XCTAssertEqual(fetcher.grok?.weekly.percent, 5, bad)
            XCTAssertNotNil(fetcher.grok?.error, bad)
        }
    }

    func testExpiredCursorLoginSendsNothing() throws {
        try signInWithCursor(expiresIn: -60)
        let result = fetch(ok("{}"))
        XCTAssertTrue(result.requests.isEmpty)
        XCTAssertTrue(try XCTUnwrap(result.usage?.error).contains("grok login"))
    }

    func testAbsurdPercentIsRejected() throws {
        try signIn(expiresIn: 3600)
        for value in ["1e30", "-5", "null", "\"7\""] {
            let usage = try XCTUnwrap(fetch(ok(#"{"config":\#(config(",\"creditUsagePercent\":\(value)"))}"#)).usage)
            XCTAssertNil(usage.weekly.percent, value)
            XCTAssertNotNil(usage.error, value)
        }
    }

    func testMissingPercentMeansNothingUsedYet() throws {
        try signIn(expiresIn: 3600)
        XCTAssertEqual(fetch(ok(#"{"config":\#(config(""))}"#)).usage?.weekly.percent, 0)
    }

    func testMonthlyPeriodIsNotShownAsWeekly() throws {
        let object = try JSONSerialization.jsonObject(with: Data(config("", type: "MONTHLY").utf8))
        let usage = GrokUsage.quota(try XCTUnwrap(object as? [String: Any]), fetchedAt: Date())
        XCTAssertNil(usage?.weekly.percent)
        XCTAssertEqual(usage?.scopedLimits.first?.window.percent, 0)
    }

    func testExpiredTokenFallsBackToNewestLogWithoutRequest() throws {
        try signIn(expiresIn: -60)
        try write(log(3, age: 7200) + log(4, age: 600), to: "logs/unified.jsonl")
        let result = fetch(ok("{}"))
        XCTAssertTrue(result.requests.isEmpty)
        XCTAssertEqual(result.usage?.weekly.percent, 4)
        XCTAssertEqual(result.usage?.isCached, true)
        XCTAssertNil(result.usage?.error, "缓存仍有效时不当成错误")
    }

    func testLogFromPreviousPeriodIsNotShown() throws {
        try signIn(expiresIn: -60)
        try write(log(80, age: 90_000, end: -60), to: "logs/unified.jsonl")
        let usage = try XCTUnwrap(fetch(nil).usage)
        XCTAssertNil(usage.weekly.percent)
        XCTAssertNotNil(usage.error)
    }

    func testFailedRequestKeepsLoggedQuotaAndReportsError() throws {
        try signIn(expiresIn: 3600)
        try write(log(4, age: 600), to: "logs/unified.jsonl")
        let usage = try XCTUnwrap(fetch(.init(data: Data(), status: 500, retryAfter: nil)).usage)
        XCTAssertEqual(usage.weekly.percent, 4)
        XCTAssertTrue(usage.isCached)
        XCTAssertTrue(try XCTUnwrap(usage.error).contains("500"))
    }

    func testLogOfAnotherAccountIsIgnored() throws {
        try signIn(expiresIn: -60)
        try write(log(20, age: 90) + log(70, age: 60, user: "u-10"), to: "logs/unified.jsonl")
        XCTAssertNil(try XCTUnwrap(fetch(nil).usage).weekly.percent)
        XCTAssertNil(fetch(nil).usage?.plan)
        try write(log(70, age: 60, user: nil), to: "logs/unified.jsonl")
        XCTAssertNil(fetch(nil).usage?.weekly.percent, "归属不明的记录不能用")
        try write(log(70, age: 60), to: "logs/unified.jsonl")
        XCTAssertEqual(fetch(nil).usage?.weekly.percent, 70)
    }

    func testMonthlyQuotaReplacesWeeklyAndSurvivesAFailure() throws {
        try signIn(expiresIn: 3600)
        var response = ok(#"{"config":\#(config(#","creditUsagePercent":30"#))}"#) as UsageFetcher.HTTPOutcome?
        let (fetcher, _) = makeFetcher { response }
        refresh(fetcher)
        response = ok(#"{"config":\#(config(#","creditUsagePercent":5"#, type: "MONTHLY"))}"#)
        refresh(fetcher)
        XCTAssertNil(fetcher.grok?.weekly.percent)
        XCTAssertEqual(fetcher.grok?.scopedLimits.first?.window.percent, 5)
        response = nil
        refresh(fetcher)
        XCTAssertEqual(fetcher.grok?.scopedLimits.first?.window.percent, 5)
        XCTAssertEqual(fetcher.grok?.isCached, true)
        XCTAssertNotNil(fetcher.grok?.error)
    }

    func testRateLimitWaitsForRetryAfter() throws {
        try signIn(expiresIn: 3600)
        var now = Date()
        var response = UsageFetcher.HTTPOutcome(data: Data(), status: 429, retryAfter: 1200)
        let (fetcher, requests) = makeFetcher(now: { now }) { response }
        refresh(fetcher)
        now += 600
        refresh(fetcher, force: false)
        XCTAssertEqual(requests().count, 1)
        now += 1200
        refresh(fetcher, force: false)
        XCTAssertEqual(requests().count, 2)
        // 手动刷新成功后立刻恢复正常轮询
        response = ok(#"{"config":\#(config(""))}"#)
        refresh(fetcher)
        now += 300
        refresh(fetcher, force: false)
        XCTAssertEqual(requests().count, 4)
        XCTAssertNil(fetcher.grok?.error)
    }

    func testCardStaysWhileLastThirtyDaysHaveUsage() {
        let model = PanelModel()
        XCTAssertFalse(model.showGrokCard)
        model.grokCost = CostSummary(monthCost: 1, monthTokens: 10)
        XCTAssertTrue(model.showGrokCard)
    }

    func testOtherIssuersAndMissingLoginSendNothing() throws {
        XCTAssertNil(fetch(ok("{}")).usage)
        try signIn(expiresIn: 3600, issuer: "https://sso.example.com")
        let result = fetch(ok("{}"))
        XCTAssertNil(result.usage)
        XCTAssertTrue(result.requests.isEmpty)
        XCTAssertEqual(result.status, AgentStatus())
    }

    private func turn(_ id: String, at date: Date, tokens: Int, ticks: Int?) -> String {
        let cost = ticks.map { #","costUsdTicks":\#($0)"# } ?? ""
        return #"{"timestamp":\#(Int(date.timeIntervalSince1970)),"params":{"update":{"sessionUpdate":"turn_completed","prompt_id":"\#(id)","usage":{"modelUsage":{"grok-4.7-build":{"totalTokens":\#(tokens)\#(cost)}}}}}}"# + "\n"
    }

    func testTurnsCountOnceAcrossForksAndKeepReportedCost() throws {
        let now = Date(), today = StatusService.aggregationCalendar.startOfDay(for: now)
        let old = turn("a", at: today.addingTimeInterval(-86_400), tokens: 100, ticks: 10_000_000_000)
        let new = turn("b", at: today.addingTimeInterval(1), tokens: 50, ticks: 5_000_000_000)
        let ancient = turn("c", at: today.addingTimeInterval(-90 * 86_400), tokens: 7, ticks: nil)
        try write(old + ancient + #"{"params":{"update":{"sessionUpdate":"turn_completed","stop_reason":"rate_limit"}}}"# + "\n",
                  to: "sessions/p/one/updates.jsonl")
        try write(old + new + #"{"half":"turn_completed"#, to: "sessions/p/two/updates.jsonl")
        let files = GrokUsage.sessionFiles(in: home)
        XCTAssertEqual(files.count, 2)
        let turns = GrokUsage.unique(try files.flatMap { GrokUsage.turns(try Data(contentsOf: $0)) })
        let cost = GrokUsage.costSummary(GrokUsage.days(turns, since: GrokUsage.monthStart(now)), now: now)
        XCTAssertEqual(cost.todayTokens, 50)
        XCTAssertEqual(cost.todayCost, 0.5, accuracy: 1e-9)
        XCTAssertEqual(cost.monthTokens, 150)
        XCTAssertEqual(cost.monthCost, 1.5, accuracy: 1e-9)
        XCTAssertFalse(cost.hasUnpriced, "窗口外的旧记录不影响提示")
    }

    func testGrok2UsageAddsToOldLogsWithoutCost() throws {
        let now = Date(), today = StatusService.aggregationCalendar.startOfDay(for: now)
        let ended = ISO8601DateFormatter().string(from: today.addingTimeInterval(1))
            .replacingOccurrences(of: "Z", with: ".903699+00:00")
        func hostTurn(_ id: String, tokens: Int) -> String {
            #"{"endedAt":"\#(ended)","turnId":"\#(id)","totalTokens":\#(tokens),"modelUsage":{"grok-4.7":{"totalTokens":\#(tokens)}}}"#
        }
        func session(_ turns: String...) -> String {
            "{\n  \"session\": {\"totalTokens\": 9},\n  \"turns\": [\n\(turns.joined(separator: ",\n"))\n]}"
        }
        try write(turn("a", at: today.addingTimeInterval(1), tokens: 100, ticks: 10_000_000_000),
                  to: "sessions/p/one/updates.jsonl")
        try write(session(hostTurn("b", tokens: 50)), to: "agent-host/sessions/one/usage.json")
        // 分叉的会话带着原来的轮次
        try write(session(hostTurn("b", tokens: 50), hostTurn("c", tokens: 7)), to: "agent-host/sessions/two/usage.json")
        try write("{}", to: "agent-host/sessions/unused/meta.json")
        try write(#"{"turns":["#, to: "agent-host/sessions/half/usage.json")

        let turns = GrokUsage.unique(GrokUsage.sessionFiles(in: home).flatMap { GrokUsage.turns(in: $0) ?? [] })
        let cost = GrokUsage.costSummary(GrokUsage.days(turns, since: GrokUsage.monthStart(now)), now: now)
        XCTAssertEqual(cost.todayTokens, 157)
        XCTAssertEqual(cost.todayCost, 1, accuracy: 1e-9)
        XCTAssertEqual(cost.unpricedModels, ["grok-4.7"], "Grok 2 不记费用")
    }

    func testOtherMacsUnderTheAccountSeeQuotaAndUsage() throws {
        let now = Date(), day = StatusService.dayKey(now)
        let calendar = StatusService.aggregationCalendar
        let yesterday = StatusService.dayKey(try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: now)))
        let quota = ProviderUsage(weekly: UsageWindow(percent: 12, resetAt: now.addingTimeInterval(86_400)),
                                  plan: "SuperGrok", fetchedAt: now.addingTimeInterval(-20))
        func snapshot(_ tokens: Int) -> BridgeSnapshot {
            var value = BridgeSnapshot()
            value.grok = AgentStatus(state: "idle")
            value.grok.quota = quota
            value.grok.accounts = [QuotaAccount(id: "grok-1", label: "Grok", usage: quota, email: "me@example.com", plan: "SuperGrok")]
            value.grokDays = [day: ["grok-4.7-build": .init(tokens: tokens, cost: 0.5)],
                              yesterday: ["grok-4.7-build": .init(tokens: 1, cost: 0.1, unpriced: true)]]
            return value
        }
        // 走一遍真实的加密、解密
        let status = ClusterLiveStatus(nodeID: "b", nodeName: "Mini", observedAt: now, local: snapshot(100))
        let cipher = try AccountCrypto.RecordCipher(.generate(timezone: "UTC"))
        let record = try CloudSync.Payload.live(status: status).seal(cipher)
        let data = try cipher.open(record.sealed, recordID: record.recordID, revision: record.revision)
        guard case .live(let received) = try ClusterCrypto.decoder.decode(CloudSync.Payload.self, from: data) else {
            return XCTFail("wrong payload")
        }

        let store = UsageStore(path: ":memory:")
        let manager = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "a", nodeName: "Studio", clusterID: "c",
            clusterSecret: Data(repeating: 1, count: 32).base64EncodedString(), timezone: nil))
        store.configureClusterStorage(nodeID: "a", nodeName: "Studio", aggregationEnabled: true)
        let empty = manager.aggregate(local: BridgeSnapshot(), now: now)
        XCTAssertEqual(empty.grok, AgentStatus(), "没有机器用 Grok 时不出现空卡片")

        MainActor.assumeIsolated { manager.acceptCloudUpdates([received]) }
        let remoteOnly = manager.aggregate(local: BridgeSnapshot(), now: now)
        XCTAssertEqual(remoteOnly.grok.accounts?.first?.email, "me@example.com")
        XCTAssertEqual(remoteOnly.grok.highestWeeklyPercent, 12)
        XCTAssertEqual(remoteOnly.grok.tokensToday, 100)
        XCTAssertEqual(GrokUsage.costSummary(remoteOnly.grokDays, now: now).monthTokens, 101)

        let both = manager.aggregate(local: snapshot(50), now: now)
        XCTAssertEqual(both.grok.accounts?.count, 1, "同一个账号只显示一行")
        XCTAssertEqual(both.grok.tokensToday, 150)
        XCTAssertEqual(try XCTUnwrap(both.grok.costToday), 1, accuracy: 1e-9)
        XCTAssertEqual(both.grok.unpricedModels, ["grok-4.7-build"])

        // 远端机器离线后，昨天的用量不能算进今天
        let tomorrow = GrokUsage.costSummary(both.grokDays, now: try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: now)))
        XCTAssertEqual(tomorrow.todayTokens, 0)
        XCTAssertEqual(tomorrow.monthTokens, 152)
    }

    func testMalformedTurnsCannotBlockSync() throws {
        func line(_ model: String, _ usage: String) -> String {
            #"{"timestamp":1,"params":{"update":{"sessionUpdate":"turn_completed","prompt_id":"a","usage":{"modelUsage":{"\#(model)":{\#(usage)}}}}}}"# + "\n"
        }
        let text = line("", #""totalTokens":5"#) + line("a\\u0000b", #""totalTokens":5"#)
            + line("m", #""totalTokens":9000000000000000000"#) + line("m", #""totalTokens":-5"#)
            + line("ok", #""totalTokens":5,"costUsdTicks":-1"#)
        let turns = GrokUsage.turns(Data(text.utf8))
        XCTAssertEqual(turns.map(\.model), ["ok"])
        XCTAssertNil(turns.first?.cost)
        var local = BridgeSnapshot()
        local.grokDays = GrokUsage.days(turns, since: .distantPast)
        XCTAssertNotNil(CloudSync.Payload.live(status: ClusterLiveStatus(
            nodeID: "a", nodeName: "Mac", observedAt: Date(), local: local)).identity)
    }

    func testMergeSkipsValuesThatWouldOverflow() {
        let bad: GrokUsage.Days = ["2026-12-24": ["m": .init(tokens: .max, cost: 1), "n": .init(tokens: -1)]]
        let good: GrokUsage.Days = ["2026-12-24": ["m": .init(tokens: 5, cost: 1)]]
        XCTAssertEqual(GrokUsage.merged([bad, good, bad])["2026-12-24"], ["m": .init(tokens: 5, cost: 1)])
    }

    func testMacWithoutGrokSendsNoGrokFields() throws {
        let data = try ClusterCrypto.encoder.encode(
            ClusterLiveStatus(nodeID: "a", nodeName: "Mac", observedAt: Date(), local: BridgeSnapshot()))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("grok"))
        // 旧版本发来的状态没有 Grok 字段，也要能读
        XCTAssertNil(try ClusterCrypto.decoder.decode(ClusterLiveStatus.self, from: data).grok)
    }

    func testGrokStaysOutOfDeviceProtocolAndCountsInMenuBar() throws {
        var snapshot = BridgeSnapshot()
        snapshot.grok.weekly.percent = 90
        let json = try JSONSerialization.jsonObject(with: snapshot.jsonData()) as? [String: Any]
        XCTAssertNil(json?["grok"])
        XCTAssertEqual(MenuBarController.menuBarWeeklyPercent(claudeWeekly: 10, codexWeekly: nil, grokWeekly: 90), 90)
    }

    func testOverviewNeverLeavesOneCardAlone() {
        XCTAssertEqual(OverviewWorkspaceView.columns(cards: 4, width: 800), 2)
        XCTAssertEqual(OverviewWorkspaceView.columns(cards: 4, width: 1100), 4)
        XCTAssertEqual(OverviewWorkspaceView.columns(cards: 3, width: 800), 3)
        XCTAssertEqual(OverviewWorkspaceView.columns(cards: 2, width: 1100), 2)
    }
}
