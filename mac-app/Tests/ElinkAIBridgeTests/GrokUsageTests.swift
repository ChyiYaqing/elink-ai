import XCTest
@testable import ElinkAIBridge

final class GrokUsageTests: XCTestCase {
    private var home: URL!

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
                guard request.url?.host == "cli-chat-proxy.grok.com" else { return nil }
                lock.holding { requests.append(request) }
                return response()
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
        let now = Date(), today = Calendar.current.startOfDay(for: now)
        let old = turn("a", at: today.addingTimeInterval(-86_400), tokens: 100, ticks: 10_000_000_000)
        let new = turn("b", at: today.addingTimeInterval(1), tokens: 50, ticks: 5_000_000_000)
        let ancient = turn("c", at: today.addingTimeInterval(-90 * 86_400), tokens: 7, ticks: nil)
        try write(old + ancient + #"{"params":{"update":{"sessionUpdate":"turn_completed","stop_reason":"rate_limit"}}}"# + "\n",
                  to: "sessions/p/one/updates.jsonl")
        try write(old + new + #"{"half":"turn_completed"#, to: "sessions/p/two/updates.jsonl")
        let files = GrokUsage.sessionFiles(in: home)
        XCTAssertEqual(files.count, 2)
        let turns = GrokUsage.unique(try files.flatMap { GrokUsage.turns(try Data(contentsOf: $0)) })
        let cost = GrokUsage.costSummary(turns, today: today, monthStart: today.addingTimeInterval(-29 * 86_400))
        XCTAssertEqual(cost.todayTokens, 50)
        XCTAssertEqual(cost.todayCost, 0.5, accuracy: 1e-9)
        XCTAssertEqual(cost.monthTokens, 150)
        XCTAssertEqual(cost.monthCost, 1.5, accuracy: 1e-9)
        XCTAssertFalse(cost.hasUnpriced, "窗口外的旧记录不影响提示")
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
