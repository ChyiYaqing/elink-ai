import XCTest
@testable import ElinkAIBridge

final class QuotaAccountTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func write(_ file: String, _ object: Any) throws -> URL {
        let url = root.appendingPathComponent(file)
        try JSONSerialization.data(withJSONObject: object).write(to: url, options: .atomic)
        return url
    }

    private func profile(_ id: String, _ file: String, source: String = "oauth") -> [String: String] {
        ["id": id, "label": "Pro", "source": source, "path": root.appendingPathComponent(file).path]
    }

    private func refresh(_ fetcher: UsageFetcher, force: Bool = true) -> BridgeSnapshot {
        let done = expectation(description: "account refresh")
        fetcher.refresh(force: force) { done.fulfill() }
        wait(for: [done], timeout: 5)
        // A real, but unattributed, rate limit from a session must never fill an account row.
        var logs = BridgeSnapshot()
        logs.codex = AgentStatus(tokensToday: 12, primary: UsageWindow(percent: 98),
                                 weekly: UsageWindow(percent: 97))
        return StatusService(usage: fetcher).applyingQuota(to: logs)
    }

    private func outcome(_ json: String, _ status: Int = 200) -> UsageFetcher.HTTPOutcome {
        UsageFetcher.HTTPOutcome(data: Data(json.utf8), status: status, retryAfter: nil)
    }

    func testSixOAuthProfilesAreIndependentFromAuthorizationThroughStatusJSON() throws {
        var config: [String: [[String: String]]] = [:]
        for id in ["home", "work"] {
            try write("claude-\(id)", ["claudeAiOauth": ["accessToken": "secret-c-\(id)"]])
            try write("codex-\(id)", ["tokens": ["access_token": "secret-x-\(id)", "account_id": "acct-\(id)"]])
            try write("gemini-\(id)", ["access_token": "secret-g-\(id)"])
            for provider in ["claude", "codex", "gemini"] {
                config[provider, default: []].append(profile(id, "\(provider)-\(id)"))
            }
        }
        let accounts = QuotaConfiguration.load(from: try write("accounts.json", config))
        XCTAssertFalse(accounts.invalid)
        let fetcher = UsageFetcher(accounts: accounts, claudeTokenProvider: {
            XCTFail("unexpected global keychain"); return .failure(.invalidClaudeCredentials)
        }, antigravityUsageProvider: {
            XCTFail("unexpected global Antigravity"); return nil
        }, requestHandler: { [self] request in
            XCTAssertFalse(request.httpShouldHandleCookies)
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            let profile = auth.hasSuffix("-home") ? "home" : "work"
            let path = request.url?.path ?? ""
            switch request.url?.host {
            case "api.anthropic.com":
                XCTAssertEqual(auth, "Bearer secret-c-\(profile)")
                return outcome(#"{"five_hour":{"utilization":\#(profile == "home" ? 11 : 22)}}"#)
            case "chatgpt.com":
                XCTAssertEqual(auth, "Bearer secret-x-\(profile)")
                XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "acct-\(profile)")
                return outcome(#"{"rate_limit":{"primary_window":{"used_percent":\#(profile == "home" ? 33 : 44)}}}"#)
            default:
                XCTAssertEqual(auth, "Bearer secret-g-\(profile)")
                if path.hasSuffix(":loadCodeAssist") {
                    return outcome(#"{"cloudaicompanionProject":"project-\#(profile)"}"#)
                }
                XCTAssertTrue(path.hasSuffix(":retrieveUserQuota"))
                let payload = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                XCTAssertEqual(payload?["project"] as? String, "project-\(profile)")
                return outcome(#"{"buckets":[{"modelId":"gemini-pro","window":"5h","remainingFraction":\#(profile == "home" ? 0.5 : 0.25),"resetTime":"2099-01-01T00:00:00Z"}]}"#)
            }
        })
        let snapshot = refresh(fetcher)
        XCTAssertEqual(snapshot.claude.accounts?.map(\.usage.primary.percent), [11, 22])
        XCTAssertEqual(snapshot.codex.accounts?.map(\.usage.primary.percent), [33, 44])
        XCTAssertEqual(snapshot.gemini.accounts?.map(\.usage.primary.percent), [50, 75])
        XCTAssertEqual(snapshot.gemini.primary.percent, 50)
        XCTAssertEqual(snapshot.codex.tokensToday, 12)
        XCTAssertNil(snapshot.codex.weekly.percent)
        let data = snapshot.jsonData()
        for forbidden in ["secret-", "acct-", "project-", root.path] {
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(forbidden))
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for provider in ["claude", "codex", "gemini"] {
            let status = try XCTUnwrap(object[provider] as? [String: Any])
            let rows = try XCTUnwrap(status["accounts"] as? [[String: Any]])
            XCTAssertEqual(rows.compactMap { $0["id"] as? String }, ["home", "work"])
            XCTAssertEqual(status["account_id"] as? String, "home")
            XCTAssertNil(rows.first?["tokens_today"])
            let key = provider == "claude" ? "five_hour_pct" : "primary_pct"
            XCTAssertEqual(rows.first?[key] as? Double, status[key] as? Double)
        }
    }

    func testAccountFailureRestartAndCredentialReplacement() throws {
        try write("auth-a", ["tokens": ["access_token": "token-a"]])
        try write("auth-b", ["tokens": ["access_token": "token-b"]])
        let accounts = QuotaConfiguration.load(from: try write("config", [
            "codex": [profile("a", "auth-a"), profile("b", "auth-b")],
            "claude": [profile("a", "missing", source: "statusline")],
            "gemini": [profile("b", "none", source: "statusline")],
        ]))
        let store = UsageStore(path: root.appendingPathComponent("cache.db").path)
        let first = UsageFetcher(cacheStore: store, accounts: accounts, requestHandler: { [self] request in
            let a = request.value(forHTTPHeaderField: "Authorization") == "Bearer token-a"
            return outcome(#"{"rate_limit":{"primary_window":{"used_percent":\#(a ? 20 : 39)}}}"#)
        })
        XCTAssertEqual(refresh(first).codex.accounts?.map(\.usage.primary.percent), [20, 39])
        let restarted = UsageFetcher(cacheStore: store, accounts: accounts, requestHandler: { [self] request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer token-b" {
                return outcome(#"{"rate_limit":{"primary_window":{"used_percent":41}}}"#)
            }
            return outcome("{}", 429)
        })
        let replay = try XCTUnwrap(refresh(restarted).codex.accounts)
        XCTAssertEqual(replay.map(\.usage.primary.percent), [20, 41])
        XCTAssertEqual(replay.map(\.usage.isCached), [true, false])
        XCTAssertTrue(replay[0].usage.error?.contains("429") == true)
        try write("auth-a", ["tokens": ["access_token": "token-other"]])
        let replaced = refresh(restarted).codex
        XCTAssertNil(replaced.primary.percent)
        XCTAssertNil(replaced.weekly.percent)
        XCTAssertEqual(replaced.accounts?.last?.usage.primary.percent, 41)
    }

    func testLocalSnapshotsRespectExpiryAndDoNotExportSourceIdentity() throws {
        let snapshot = try write("ag", ["email": "nobody@example.org", "quota": [
            "gemini-5h": ["remaining_fraction": 0.25],
            "gemini-weekly": ["remaining_fraction": 0.5, "reset_time": "2099-01-01T00:00:00Z"],
            "3p-5h": ["remaining_fraction": 0.5],
        ]])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7 * 3600)],
                                              ofItemAtPath: snapshot.path)
        try write("cli", ["command": ["data": ["groups": [["buckets": [
            ["id": "gemini-weekly", "remaining_fraction": 0.125],
        ]]]]]])
        try write("claude", ["rate_limits": ["five_hour": ["used_percentage": 5]]])
        let accounts = QuotaConfiguration.load(from: try write("config", [
            "codex": [profile("a", "not-logged-in")],
            "claude": [profile("a", "claude", source: "statusline")],
            "gemini": [profile("a", "ag", source: "statusline"), profile("b", "cli", source: "statusline")],
        ]))
        let result = refresh(UsageFetcher(accounts: accounts, requestHandler: { _ in
            XCTFail("missing files should not consult global authentication")
            return nil
        }))
        XCTAssertEqual(result.claude.primary.percent, 5)
        XCTAssertNotNil(result.codex.error)
        XCTAssertNil(result.gemini.primary.percent)
        XCTAssertEqual(result.gemini.scopedLimits, [])
        XCTAssertTrue(result.gemini.usageCached)
        XCTAssertEqual(result.gemini.weekly.percent, 50)
        XCTAssertEqual(result.gemini.highestWeeklyPercent, 87.5)
        XCTAssertFalse(String(decoding: result.jsonData(), as: UTF8.self).contains("nobody"))
    }

    func testConfigRejectsDuplicateIDsOrFilesAndSensitiveLabels() throws {
        let a = profile("a", "file")
        var bad = profile("b", "other")
        bad["label"] = "account@example.org"
        for rows in [[a, profile("a", "other")], [a, profile("b", "file")], [bad]] {
            let config = QuotaConfiguration.load(from: try write("invalid", ["gemini": rows]))
            XCTAssertTrue(config.invalid)
            let snapshot = refresh(UsageFetcher(accounts: config))
            XCTAssertNil(snapshot.codex.primary.percent)
            XCTAssertTrue(snapshot.gemini.error?.contains("accounts.json") == true)
        }
        XCTAssertFalse(QuotaConfiguration.load(from: root.appendingPathComponent("absent")).invalid)
    }

    func testClusterDoesNotReviveRemovedLocalAccountsFromPeerEchoes() {
        let now = Date()
        func status(_ id: String, age: TimeInterval) -> ClusterLiveStatus {
            ClusterLiveStatus(nodeID: id, nodeName: id, observedAt: now.addingTimeInterval(-age),
                              claude: AgentStatus(), codex: AgentStatus(), gemini: AgentStatus())
        }
        let peers = ClusterManager.quotaPeers(
            [status("local", age: 30), status("peer", age: 20), status("expired", age: 8 * 86400)],
            excluding: "local", now: now
        )
        XCTAssertEqual(peers.map(\.nodeID), ["peer"])
    }

    func testClusterOnlyChoosesFresherValuesWithinOneID() throws {
        let now = Date()
        func row(_ id: String, _ used: Double, _ age: Double) -> QuotaAccount {
            QuotaAccount(id: id, label: "Pro", usage: ProviderUsage(
                primary: UsageWindow(percent: used), fetchedAt: now.addingTimeInterval(-age)))
        }
        let remote = AgentStatus(accounts: [row("a", 72, 1), row("b", 19, 2)])
        let local = AgentStatus(accounts: [row("b", 38, 1), row("a", 18, 5)])
        let legacy = AgentStatus(primary: UsageWindow(percent: 99))
        let merged = try XCTUnwrap(ClusterManager.mergeAccounts(
            [(now, remote), (now, legacy), (now, local)], now: now))
        XCTAssertEqual(merged.map(\.id), ["b", "a"])
        XCTAssertEqual(merged.map(\.usage.primary.percent), [38, 72])
        XCTAssertNil(ClusterManager.mergeAccounts([(now, legacy)], now: now))
        let data = try ClusterCrypto.encoder.encode(local)
        XCTAssertEqual(try ClusterCrypto.decoder.decode(AgentStatus.self, from: data).accounts?.map(\.id), ["b", "a"])
    }
}
