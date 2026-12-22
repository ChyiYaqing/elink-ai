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
        }, geminiCredentialsProvider: {
            XCTFail("unexpected global Gemini CLI"); return nil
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

    private func jwt(_ claims: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        return "test.\(data).signature"
    }

    func testAutomaticCollectsThreeAccountsWithoutConfigurationAndDoesNotExportSecrets() throws {
        let token = try jwt(["sub": "test-codex-user",
                             "https://api.openai.com/profile": ["email": "private-codex@example.test"]])
        let claudeConfig = Data(#"{"oauthAccount":{"accountUuid":"private-account","organizationUuid":"private-org","emailAddress":"private-claude@example.test"}}"#.utf8)
        let agy = Data(#"{"email":"private@example.test","command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.30}]}]}}}"#.utf8)
        let emptyCache = root.appendingPathComponent("missing-antigravity").path
        let fetcher = UsageFetcher(claudeCredentialProvider: {
            .success(UsageFetcher.ClaudeCredential(token: "private-token", expiresAt: nil,
                quotaOwnerID: QuotaIdentity.account("claude-oauth", parts: ["private-account", "private-org"])))
        }, codexCredentialsProvider: {
            .success((token, "private-workspace"))
        }, claudeConfigProvider: { claudeConfig },
        geminiCredentialsProvider: { nil }, antigravityStatuslinePath: emptyCache, antigravityUsageProvider: { agy },
        requestHandler: { [self] request in
            switch request.url?.host {
            case "api.anthropic.com": return outcome(#"{"five_hour":{"utilization":20}}"#)
            case "chatgpt.com": return outcome(#"{"rate_limit":{"primary_window":{"used_percent":35}}}"#)
            default: XCTFail("unexpected upstream"); return nil
            }
        })
        let snapshot = refresh(fetcher)
        XCTAssertEqual(snapshot.claude.accounts?.first?.usage.primary.percent, 20)
        XCTAssertEqual(snapshot.codex.accounts?.first?.usage.primary.percent, 35)
        XCTAssertNil(snapshot.codex.accounts?.first?.usage.weekly.percent, "Do not attach the legacy log's weekly window")
        XCTAssertEqual(snapshot.gemini.accounts?.first?.usage.weekly.percent, 70)
        XCTAssertEqual([snapshot.claude, snapshot.codex, snapshot.gemini].map { $0.accounts?.first?.displayName },
                       ["private-claude@example.test", "private-codex@example.test", "private@example.test"])
        XCTAssertNil(fetcher.localAccounts.claude)
        XCTAssertNil(fetcher.localAccounts.antigravity)
        let publicJSON = String(decoding: snapshot.jsonData(), as: UTF8.self)
        let wireData = try ClusterCrypto.encoder.encode(snapshot)
        let wire = String(decoding: wireData, as: UTF8.self)
        for forbidden in ["private", "@example.test", "quotaSource", "quotaOwnerID", "test-codex-user", token] {
            XCTAssertFalse(publicJSON.contains(forbidden), "LAN JSON must not expose \(forbidden)")
        }
        for forbidden in ["quotaSource", "quotaOwnerID", "test-codex-user", "private-token",
                          "private-account", "private-org", "private-workspace", token] {
            XCTAssertFalse(wire.contains(forbidden), "Cluster wire must not expose unprotected account material")
        }
        let decoded = try ClusterCrypto.decoder.decode(BridgeSnapshot.self, from: wireData)
        XCTAssertEqual([decoded.claude, decoded.codex, decoded.gemini].map { $0.accounts?.first?.email },
                       ["private-claude@example.test", "private-codex@example.test", "private@example.test"])
        let rawGemini = try XCTUnwrap(QuotaIdentity.antigravity(email: "private@example.test"))
        XCTAssertNotEqual(rawGemini, snapshot.gemini.accounts?.first?.id)
        XCTAssertEqual(snapshot.gemini.accounts?.first?.id, ClusterCrypto.protectedQuotaID(rawGemini))
        let otherCluster = try ClusterCrypto.clusterKey(ClusterCredentials(nodeID: "example", nodeName: "Example",
            clusterID: "other", clusterSecret: Data(repeating: 17, count: 32).base64EncodedString(), timezone: nil))
        XCTAssertNotEqual(snapshot.gemini.accounts?.first?.id,
                          ClusterCrypto.protectedQuotaID(rawGemini, clusterKey: otherCluster))
    }

    private func geminiDevice(agy: Bool, project: String?, status: @escaping () -> Int = { 200 },
                              subject: String? = "private-sub", cacheStore: UsageStore? = nil) throws -> UsageFetcher {
        var credentials = ["access_token": "secret-one"]
        if let subject {
            credentials["id_token"] = try jwt(["iss": "https://accounts.google.com", "sub": subject, "email": "cli@example.test"])
        }
        let data = try JSONSerialization.data(withJSONObject: credentials)
        return UsageFetcher(
            cacheStore: cacheStore,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil }, claudeStatuslinePath: root.appendingPathComponent("missing").path,
            geminiCredentialsProvider: { UsageFetcher.geminiCredentials(fileData: data) },
            antigravityStatuslinePath: root.appendingPathComponent("agy").path,
            antigravityUsageProvider: {
                guard agy else { return nil }
                return Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.25}]}]}}}"#.utf8)
            }, antigravityLoginProvider: { Data("Signed in as agy@example.test (Google OAuth).".utf8) },
            requestHandler: { [self] request in
                if request.url?.path.hasSuffix(":loadCodeAssist") == true {
                    return project.map { outcome(#"{"cloudaicompanionProject":"\#($0)"}"#) }
                }
                return outcome(#"{"buckets":[{"modelId":"gemini-pro","remainingFraction":0.5}]}"#, status())
            })
    }

    func testAutomaticGeminiPublishesSeparatePoolsAndMergesAcrossDevices() throws {
        let key = "GOOGLE_CLOUD_PROJECT"
        let previous = ProcessInfo.processInfo.environment[key]
        setenv(key, "one", 1)
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        let local = refresh(try geminiDevice(agy: true, project: "one")).gemini
        let accounts = try XCTUnwrap(local.accounts)
        XCTAssertEqual(accounts.map(\.usage.weekly.percent), [75, nil])
        XCTAssertEqual(accounts.map(\.usage.primary.percent), [nil, 50])
        XCTAssertEqual(local.weekly.percent, 75)
        XCTAssertNil(local.primary.percent)
        XCTAssertEqual(Set(accounts.map(\.id)).count, 2)
        XCTAssertTrue(accounts.allSatisfy { QuotaAccount.valid(id: $0.id, label: $0.label) })
        XCTAssertTrue(accounts.first?.label.contains("Antigravity") == true)
        XCTAssertTrue(accounts.last?.label.contains("Gemini CLI") == true)
        let heading = CompactPopoverView.quotaIdentity(local, localEmail: nil).heading
        XCTAssertEqual(heading, "agy@example.test")
        XCTAssertNil(UsagePresentation.QuotaOwner(accounts.first, among: accounts).identityCaption)
        XCTAssertEqual(UsagePresentation.QuotaOwner(accounts.last, among: accounts).identityCaption, "Gemini CLI")
        XCTAssertEqual(CompactPopoverView.accountLabel(accounts.last!, among: accounts), "Gemini CLI · cli@example.test")
        let publicJSON = String(decoding: BridgeSnapshot(gemini: local).jsonData(), as: UTF8.self)
        for secret in ["@example.test", "private-sub", "secret-one"] {
            XCTAssertFalse(publicJSON.contains(secret), "LAN JSON must not expose \(secret)")
        }
        let wire = try ClusterCrypto.encoder.encode(local)
        for secret in ["private-sub", "secret-one", "quotaSource", "quotaOwnerID"] {
            XCTAssertFalse(String(decoding: wire, as: UTF8.self).contains(secret))
        }
        let remote = try ClusterCrypto.decoder.decode(AgentStatus.self, from: wire)
        XCTAssertEqual(remote.accounts?.map(\.email), ["agy@example.test", "cli@example.test"])
        var cli = refresh(try geminiDevice(agy: false, project: "one")).gemini
        XCTAssertEqual(cli.accounts?.count, 1)
        XCTAssertEqual(cli.primary.percent, 50)
        XCTAssertEqual(cli.accounts?.first?.id, accounts.last?.id)
        XCTAssertFalse(CompactPopoverView.quotaIdentity(cli, localEmail: nil).heading?.contains("Gemini CLI") == true)
        let legacy = try XCTUnwrap(QuotaIdentity.account("gemini-code-assist", parts: ["private-sub", "one"]))
        let legacyID = ClusterCrypto.protectedQuotaID(legacy)
        XCTAssertEqual(cli.accounts?.first?.id, legacyID)
        cli.accounts = [QuotaAccount(id: legacyID, label: QuotaIdentity.automaticLabel(legacyID), usage: cli.quota)]
        let other = refresh(try geminiDevice(agy: false, project: "one", subject: "another")).gemini
        setenv(key, "two", 1)
        let differentProject = refresh(try geminiDevice(agy: false, project: "two")).gemini
        XCTAssertNotEqual(differentProject.accounts?.first?.id, accounts.last?.id)
        let now = Date()
        let nodes = [("mini", remote), ("pro", other), ("air", cli)].map { node, status in
            ClusterLiveStatus(nodeID: node, nodeName: node, observedAt: now,
                              claude: AgentStatus(), codex: AgentStatus(), gemini: status)
        }
        let merged = try XCTUnwrap(ClusterManager.mergeAccounts(
            ClusterManager.quotaObservations("gemini", from: nodes), now: now))
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged.first?.id, accounts.first?.id)
        XCTAssertEqual(merged.filter { $0.id == cli.accounts?.first?.id }.count, 1)
    }

    func testAnonymousGeminiCLIStaysNodeScopedAlongsideStaleAntigravity() throws {
        let file = try write("agy", ["email": "agy@example.test", "quota": ["gemini-weekly": ["remaining_fraction": 0.25]]])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-900)], ofItemAtPath: file.path)
        let status = refresh(try geminiDevice(agy: false, project: "one", subject: nil)).gemini
        let rows = try XCTUnwrap(status.accounts)
        XCTAssertEqual(status.primary.percent, 50)
        XCTAssertEqual(rows.map(\.usage.primary.percent), [50, nil])
        XCTAssertEqual(rows.map(\.usage.weekly.percent), [nil, 75])
        XCTAssertEqual(rows.first?.label, "Gemini CLI")
        XCTAssertEqual(rows.first?.unidentified, true)
        XCTAssertTrue(rows.first?.id.hasPrefix("node-") == true)
        XCTAssertEqual(rows.last?.geminiProduct, "Antigravity")
        XCTAssertTrue(rows.last?.usage.isCached == true)
    }

    func testExpiredRemoteAntigravityDoesNotDisplaceLocalGeminiCLI() throws {
        let now = Date()
        let local = refresh(try geminiDevice(agy: false, project: "one")).gemini
        var remote = refresh(try geminiDevice(agy: true, project: "one", status: { 403 })).gemini
        remote.accounts?[0].usage.weekly.resetAt = now.addingTimeInterval(-1)
        let rows = try XCTUnwrap(ClusterManager.mergeAccounts([(now, remote), (now, local)], now: now))
        XCTAssertEqual(rows.map(\.geminiProduct), ["Gemini CLI", "Antigravity"])
        XCTAssertEqual(rows.first?.usage.primary.percent, 50)
        XCTAssertEqual(rows.last?.usage.hasWindows, false)
    }

    func testGeminiCLIBackoffDoesNotPauseOtherAutomaticSources() throws {
        let cases: [(Int, TimeInterval?, TimeInterval)] = [(429, nil, 300), (503, 600, 605)]
        for (code, retry, delay) in cases {
            var now = Date()
            var polls: [String: Int] = [:]
            let fetcher = UsageFetcher(claudeCredentialProvider: {
                polls["claude", default: 0] += 1
                return .failure(.invalidClaudeCredentials)
            }, codexCredentialsProvider: {
                polls["codex", default: 0] += 1
                return .failure(.missingCodexFile)
            }, claudeStatuslinePath: root.appendingPathComponent("none").path,
            geminiCredentialsProvider: {
                .success(.init(accessToken: "token", refreshToken: nil, expiresAt: nil, quotaSubject: "subject"))
            }, antigravityStatuslinePath: root.appendingPathComponent("agy").path,
            antigravityUsageProvider: {
                polls["agy", default: 0] += 1
                return nil
            }, pollTime: { now }, requestHandler: { [self] request in
                if request.url?.path.hasSuffix(":loadCodeAssist") == true {
                    return outcome(#"{"cloudaicompanionProject":"one"}"#)
                }
                polls["cli", default: 0] += 1
                return .init(data: Data(), status: code, retryAfter: retry)
            })
            let first = refresh(fetcher, force: false).gemini
            now.addTimeInterval(delay - 60)
            let second = refresh(fetcher, force: false).gemini
            XCTAssertEqual(polls, ["claude": 2, "codex": 2, "agy": 2, "cli": 1])
            XCTAssertEqual(second.accounts?.first?.id, try XCTUnwrap(first.accounts?.first?.id))
            now.addTimeInterval(60)
            _ = refresh(fetcher, force: false)
            XCTAssertEqual(polls["cli"], 2)
        }
    }

    func testForbiddenGeminiCLIIsAbsentEvenAfterSuccessfulQuota() throws {
        var code = 200
        let fetcher = try geminiDevice(agy: false, project: "one", status: { code })
        XCTAssertEqual(refresh(fetcher).gemini.primary.percent, 50)
        code = 429
        let limited = refresh(fetcher).gemini
        XCTAssertEqual(limited.primary.percent, 50)
        XCTAssertTrue(limited.error?.contains("429") == true)
        code = 403
        let forbidden = refresh(fetcher).gemini
        XCTAssertNil(forbidden.accounts)
        XCTAssertNil(forbidden.error)
        XCTAssertFalse(forbidden.quota.hasWindows)
        code = 200
        XCTAssertEqual(refresh(fetcher).gemini.accounts?.count, 1)
    }

    func testForbiddenGeminiCLIInvalidatesOnlyItsPersistedQuota() throws {
        for key in ["GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT_ID"] {
            if let previous = ProcessInfo.processInfo.environment[key] {
                unsetenv(key)
                addTeardownBlock { setenv(key, previous, 1) }
            }
        }
        let path = root.appendingPathComponent("gemini.db").path
        func poll(_ code: Int, project: String = "one") throws -> AgentStatus {
            let fetcher = try geminiDevice(agy: false, project: project, status: { code },
                                           cacheStore: UsageStore(path: path))
            return refresh(fetcher).gemini
        }
        XCTAssertEqual(try poll(200, project: "two").primary.percent, 50)
        XCTAssertEqual(try poll(200).primary.percent, 50)
        XCTAssertNil(try poll(403).accounts)
        let limited = try poll(429)
        XCTAssertFalse(limited.quota.hasWindows)
        XCTAssertFalse(limited.accounts?.contains { $0.usage.hasWindows } == true)
        let restored = try poll(429, project: "two")
        XCTAssertTrue(restored.quota.isCached)
        XCTAssertEqual(restored.primary.percent, 50)
    }

    func testForbiddenNamedGeminiCLIDoesNotFallBackToAutomaticDiscovery() throws {
        try write("gemini-oauth", ["access_token": "test"])
        let accounts = QuotaConfiguration.load(from: try write("accounts.json", [
            "gemini": [profile("work", "gemini-oauth")]
        ]))
        try write("agy", ["email": "other@example.test", "quota": ["gemini-weekly": ["remaining_fraction": 0.25]]])
        let fetcher = UsageFetcher(accounts: accounts,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeStatuslinePath: root.appendingPathComponent("none").path,
            antigravityStatuslinePath: root.appendingPathComponent("agy").path,
            requestHandler: { [self] _ in outcome("{}", 403) })
        let status = refresh(fetcher).gemini
        XCTAssertNil(status.accounts)
        XCTAssertNil(status.error)
        XCTAssertFalse(status.quota.hasWindows)
    }

    func testAntigravityStatuslineMustMatchLoginEvenWhenUsageFailsOrFileChanges() throws {
        let file = try write("agy", ["email": "agy@example.test", "quota": ["gemini-weekly": ["remaining_fraction": 0.25]]])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: file.path)
        let fetcher = try geminiDevice(agy: false, project: nil, status: { 403 })
        let status = refresh(fetcher).gemini
        XCTAssertEqual(status.accounts?.count, 1)
        XCTAssertNil(status.error)
        XCTAssertEqual(status.weekly.percent, 75)

        try write("agy", ["email": "switched@example.test", "quota": ["gemini-5h": ["remaining_fraction": 0.5]]])
        let next = StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot()).gemini
        XCTAssertEqual(next.weekly.percent, 75)
        XCTAssertNil(next.primary.percent)
        XCTAssertEqual(next.accounts?.first?.id, status.accounts?.first?.id)
        let failed = refresh(fetcher).gemini
        XCTAssertNil(failed.accounts)
        XCTAssertFalse(failed.quota.hasWindows)

        try write("agy", ["email": "AGY@example.test", "quota": ["gemini-5h": ["remaining_fraction": 0.5]]])
        let matching = StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot()).gemini
        XCTAssertEqual(matching.primary.percent, 50)
        XCTAssertNil(matching.weekly.percent)
        XCTAssertEqual(matching.accounts?.first?.id, status.accounts?.first?.id)
    }

    func testNewerAnonymousStatuslinePreservesVerifiedAntigravityUsage() throws {
        let fetcher = try geminiDevice(agy: true, project: nil, status: { 403 })
        let account = try XCTUnwrap(refresh(fetcher).gemini.accounts?.first)
        let file = try write("agy", ["quota": ["gemini-5h": ["remaining_fraction": 0.5]]])
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)

        let next = StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot()).gemini
        XCTAssertEqual(next.accounts?.first?.id, account.id)
        XCTAssertEqual(next.weekly.percent, 75)
        XCTAssertNil(next.primary.percent)
    }

    func testAnonymousStatuslineIsRejectedWhenAntigravityLoginSwitchesDuringQuery() throws {
        let file = try write("agy", ["quota": ["gemini-weekly": ["remaining_fraction": 0.25]]])
        var login: String? = "a@example.test"
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil }, claudeStatuslinePath: root.appendingPathComponent("missing").path,
            geminiCredentialsProvider: { nil }, antigravityStatuslinePath: file.path,
            antigravityUsageProvider: {
                login = "b@example.test"
                return nil
            }, antigravityLoginProvider: {
                login.map { Data("Signed in as \($0) (Google OAuth).".utf8) }
            })
        let switched = refresh(fetcher).gemini
        XCTAssertFalse(switched.quota.hasWindows)
        XCTAssertNil(switched.accounts)
        XCTAssertEqual(fetcher.localAccounts.antigravity, "b@example.test")

        login = nil
        let unknownBefore = refresh(fetcher).gemini
        XCTAssertEqual(unknownBefore.weekly.percent, 75)
        XCTAssertNil(unknownBefore.accounts)
    }

    func testFreshAntigravityStatuslineWithoutEmailStaysAnonymous() throws {
        let quota = ["gemini-weekly": ["remaining_fraction": 0.25]]
        try write("agy", ["quota": quota])
        let fetcher = try geminiDevice(agy: false, project: nil, status: { 403 })
        let anonymous = refresh(fetcher).gemini
        XCTAssertEqual(anonymous.weekly.percent, 75)
        XCTAssertNil(anonymous.accounts)
        XCTAssertNil(fetcher.gemini.quotaOwnerID)
        XCTAssertNil(fetcher.gemini.accountEmail)

        try write("agy", ["email": "other@example.test", "quota": quota])
        let mismatched = refresh(fetcher).gemini
        XCTAssertFalse(mismatched.quota.hasWindows)
        XCTAssertNil(mismatched.accounts)
    }

    func testAntigravityLogoutRejectsFreshCacheButUnreadableLoginAllowsIt() throws {
        let file = try write("agy", ["email": "old@example.test", "quota": ["gemini-weekly": ["remaining_fraction": 0.25]]])
        var login: Data? = Data("Signed in as old@example.test (Google OAuth).".utf8)
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeStatuslinePath: root.appendingPathComponent("none").path,
            geminiCredentialsProvider: { nil }, antigravityStatuslinePath: file.path,
            antigravityUsageProvider: { nil }, antigravityLoginProvider: { login })
        XCTAssertNil(StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot()).gemini.accounts)
        XCTAssertEqual(refresh(fetcher).gemini.accounts?.count, 1)
        login = Data("Error: not signed in; run 'agy login' to sign in\n".utf8)
        let signedOut = refresh(fetcher).gemini
        XCTAssertNil(signedOut.accounts)
        XCTAssertFalse(signedOut.quota.hasWindows)
        login = nil
        XCTAssertEqual(refresh(fetcher).gemini.accounts?.count, 1)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-900)], ofItemAtPath: file.path)
        XCTAssertNil(refresh(fetcher).gemini.accounts)
    }

    func testGeminiCLIRetainsIdentityWhenRenewalFails() throws {
        let valid = refresh(try geminiDevice(agy: false, project: "one")).gemini
        let expired = refresh(try geminiDevice(agy: true, project: "one", status: { 401 })).gemini
        XCTAssertEqual(expired.accounts?.count, 2)
        XCTAssertEqual(expired.accounts?.last?.id, valid.accounts?.first?.id)
        XCTAssertNotNil(expired.accounts?.last?.usage.error)
        XCTAssertNil(expired.error)
    }

    func testStableAntigravityLoginMergesOnlyTheSameAccountAcrossMacs() throws {
        var email = "Work@example.test"
        var remaining = 0.75
        var calls: [String] = []
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil }, claudeStatuslinePath: root.appendingPathComponent("missing").path,
            geminiCredentialsProvider: { nil }, antigravityStatuslinePath: root.appendingPathComponent("none").path,
            antigravityUsageProvider: {
                calls.append("usage")
                return Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":\#(remaining)}]}]}}}"#.utf8)
            }, antigravityLoginProvider: {
                calls.append("login")
                return Data("Signed in as \(email) (Google OAuth).".utf8)
            })
        let snapshot = refresh(fetcher)
        XCTAssertFalse(String(decoding: snapshot.jsonData(), as: UTF8.self).contains("@example.test"))
        var local = snapshot.gemini
        XCTAssertEqual(calls, ["login", "usage", "login"])
        XCTAssertNil(fetcher.localAccounts.antigravity)
        let id = try XCTUnwrap(QuotaIdentity.antigravity(email: "work@example.test"))
        XCTAssertEqual(local.accounts?.first?.id, ClusterCrypto.protectedQuotaID(id))
        XCTAssertEqual(local.accounts?.first?.email, "work@example.test")

        let now = Date()
        local.accounts?[0].usage.fetchedAt = now.addingTimeInterval(-60)
        func mergedWithPeer() throws -> [QuotaAccount] {
            var peer = refresh(fetcher).gemini
            peer.accounts?[0].usage.fetchedAt = now
            XCTAssertFalse(String(decoding: BridgeSnapshot(gemini: peer).jsonData(), as: UTF8.self).contains("@example.test"))
            let wire = try ClusterCrypto.encoder.encode(peer)
            let remote = try ClusterCrypto.decoder.decode(AgentStatus.self, from: wire)
            XCTAssertEqual(remote.accounts?.first?.email, email.lowercased())
            let nodes = [("mini", remote), ("air", local)].map { node, status in
                ClusterLiveStatus(nodeID: node, nodeName: node, observedAt: now,
                                  claude: AgentStatus(), codex: AgentStatus(), gemini: status)
            }
            return try XCTUnwrap(ClusterManager.mergeAccounts(
                ClusterManager.quotaObservations("gemini", from: nodes), now: now))
        }
        email = "work@example.test"
        remaining = 0.50
        let merged = try mergedWithPeer()
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.usage.weekly.percent, 50)
        XCTAssertEqual(merged.first?.displayName, "work@example.test")
        XCTAssertEqual(merged.first?.sourceNode, "mini")

        email = "other@example.test"
        remaining = 0.75
        XCTAssertEqual(try mergedWithPeer().count, 2, "Equal quota does not imply the same account")
    }

    func testAntigravityNeverAttributesAnUnstableLoginOrOverridesConflictingFields() throws {
        var login: Data? = Data("Signed in as a@example.test (Google OAuth).".utf8)
        var next: Data? = login
        var fields = ""
        var nested = ""
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil }, claudeStatuslinePath: root.appendingPathComponent("missing").path,
            geminiCredentialsProvider: { nil }, antigravityStatuslinePath: root.appendingPathComponent("none").path,
            antigravityUsageProvider: {
                login = next
                return Data("""
                {\(fields)"command":{"data":{\(nested)"groups":[{"buckets":[
                    {"id":"gemini-weekly","remaining_fraction":0.30}
                ]}]}}}
                """.utf8)
            }, antigravityLoginProvider: { login })
        let initial = try XCTUnwrap(refresh(fetcher).gemini.accounts?.first)
        next = Data("Signed in as b@example.test (Google OAuth).".utf8)
        let switching = refresh(fetcher).gemini
        XCTAssertNil(switching.accounts)
        XCTAssertEqual(switching.weekly.percent, 70)
        XCTAssertEqual(fetcher.localAccounts.antigravity, "b@example.test")
        let changed = try XCTUnwrap(refresh(fetcher).gemini.accounts?.first)
        XCTAssertNotEqual(changed.id, initial.id)
        XCTAssertEqual(changed.email, "b@example.test")
        next = Data("Not signed in.".utf8)
        XCTAssertNil(refresh(fetcher).gemini.accounts)
        XCTAssertNil(fetcher.localAccounts.antigravity)

        login = Data("Signed in as a@example.test (Google OAuth).".utf8)
        next = login
        fields = #""email":"bad@","#
        XCTAssertNil(refresh(fetcher).gemini.accounts)
        fields = #""email":"a@example.test","#
        nested = #""account":{"email":"b@example.test"},"#
        XCTAssertNil(refresh(fetcher).gemini.accounts)
        fields = ""
        XCTAssertNil(refresh(fetcher).gemini.accounts, "A different embedded email cannot override the current login")
        nested = ""
        XCTAssertEqual(refresh(fetcher).gemini.accounts?.first?.id, initial.id)
    }

    func testLocalAccountsStaySeparateFromAnonymousQuotaAndClearOnLogout() throws {
        let cache = try write("last.json", ["rate_limits": ["seven_day": [
            "used_percentage": 100, "resets_at": Int(Date().timeIntervalSince1970) + 86400
        ]]])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-22 * 3600)],
                                              ofItemAtPath: cache.path)
        var config: Data? = Data(#"{"oauthAccount":{"emailAddress":"local-claude@example.test"}}"#.utf8)
        var login: Data? = Data("Signed in as local-agy@example.test (Google OAuth).\n".utf8)
        var allowSingleLoginCheck = false
        var cli = #"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.30}]}]}}}"#
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.expiredClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeRefresher: { _ in false }, claudeConfigProvider: { config },
            claudeStatuslinePath: cache.path, geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("missing").path,
            antigravityUsageProvider: {
                allowSingleLoginCheck = true
                return Data(cli.utf8)
            }, antigravityLoginProvider: {
                // A single successful check can supply a local hint only.
                guard allowSingleLoginCheck else { return nil }
                allowSingleLoginCheck = false
                return login
            },
            requestHandler: { _ in XCTFail("no API calls expected"); return nil })
        let snapshot = refresh(fetcher)
        XCTAssertEqual(fetcher.localAccounts.claude, "local-claude@example.test")
        XCTAssertEqual(fetcher.localAccounts.antigravity, "local-agy@example.test")
        XCTAssertNotNil(snapshot.claude.error)
        XCTAssertTrue(snapshot.claude.usageCached)
        XCTAssertEqual(snapshot.claude.weekly.percent, 100)
        XCTAssertEqual(snapshot.gemini.weekly.percent, 70)
        for status in [snapshot.claude, snapshot.gemini] { XCTAssertNil(status.accounts) }
        for data in [snapshot.jsonData(), try ClusterCrypto.encoder.encode(snapshot)] {
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("@example.test"))
        }

        config = Data(#"{"oauthAccount":{"emailAddress":"switched@example.test"}}"#.utf8)
        login = Data("Signed in as switched@example.test (Google OAuth).".utf8)
        _ = refresh(fetcher)
        XCTAssertEqual(fetcher.localAccounts.claude, "switched@example.test")
        XCTAssertEqual(fetcher.localAccounts.antigravity, "switched@example.test")

        config = Data(#"{"oauthAccount":{"emailAddress":"bad@"}}"#.utf8)
        login = Data("Error: signed out of local-agy@example.test".utf8)
        _ = refresh(fetcher)
        XCTAssertNil(fetcher.localAccounts.claude)
        XCTAssertNil(fetcher.localAccounts.antigravity)

        config = nil
        login = nil
        try FileManager.default.removeItem(at: cache)
        XCTAssertNil(refresh(fetcher).claude.weekly.percent)
        XCTAssertNil(fetcher.localAccounts.claude)
        XCTAssertNil(fetcher.localAccounts.antigravity)

        login = Data("Signed in as other@example.test (Google OAuth).".utf8)
        cli = cli.replacingOccurrences(of: #""command":"#, with: #""email":"owner@example.test","command":"#)
        let conflict = refresh(fetcher).gemini
        XCTAssertNil(conflict.accounts)
        XCTAssertFalse(conflict.quota.hasWindows)
        XCTAssertEqual(fetcher.localAccounts.antigravity, "other@example.test")

        login = nil
        XCTAssertEqual(refresh(fetcher).gemini.accounts?.first?.email, "owner@example.test")
        XCTAssertNil(fetcher.localAccounts.antigravity)
    }

    func testAntigravityLoginRejectsAmbiguousOrMalformedOutput() {
        for line in ["Signed in as bad@ (Google OAuth).",
                     "Signed in as a@test b@test (Google OAuth).",
                     "Signed in as a@test (Google OAuth).\nSigned in as b@test (Google OAuth).",
                     "Not signed in. Last login: a@test"] {
            XCTAssertNil(UsageFetcher.antigravityLoginEmail(Data(line.utf8)))
        }
    }

    func testClaudeEmailRequiresTheSameAccountAndOrganization() {
        let config = Data(#"{"oauthAccount":{"accountUuid":"user","organizationUuid":"org","emailAddress":"me@example.test"}}"#.utf8)
        func email(_ user: String, _ org: String) -> String? {
            UsageFetcher.claudeEmail(ownerID: QuotaIdentity.account("claude-oauth", parts: [user, org]), config: config)
        }
        XCTAssertEqual(email("user", "org"), "me@example.test")
        XCTAssertNil(email("other", "org"))
        XCTAssertNil(email("user", "other"))
        XCTAssertNil(UsageFetcher.claudeEmail(ownerID: nil, config: config))
    }

    func testMergedAccountKeepsLocalEmailWhenAPeerObservationIsNewer() throws {
        let now = Date()
        func status(_ percent: Double, age: Double, email: String?) -> AgentStatus {
            let usage = ProviderUsage(primary: UsageWindow(percent: percent), fetchedAt: now.addingTimeInterval(-age))
            var value = AgentStatus()
            value.accounts = [QuotaAccount(id: "same", label: "Account", usage: usage, email: email)]
            value.quota = usage
            return value
        }
        let merged = try XCTUnwrap(ClusterManager.mergeAccounts([
            (now, status(42, age: 5, email: nil)),
            (now, status(30, age: 60, email: "me@example.test")),
        ], now: now)?.first)
        XCTAssertEqual(merged.usage.primary.percent, 42)
        XCTAssertEqual(merged.displayName, "me@example.test")
    }

    func testAutomaticRestartRestoresOnlyTheSameCredentialAndScopeOnRateLimit() throws {
        let projectVariables = ["GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT_ID"]
        let environment = ProcessInfo.processInfo.environment
        for key in projectVariables { unsetenv(key) }
        defer {
            for key in projectVariables {
                if let previous = environment[key] { setenv(key, previous, 1) }
            }
        }
        let path = root.appendingPathComponent("automatic.db").path
        let token = try jwt(["sub": "private-test-user"])
        let reset = Int(Date().timeIntervalSince1970) + 3600
        func make(_ status: Int, token: String, scope: String = "first") -> UsageFetcher {
            UsageFetcher(cacheStore: UsageStore(path: path), claudeCredentialProvider: {
                .success(.init(token: "claude-test-token", expiresAt: nil, quotaOwnerID:
                    QuotaIdentity.account("claude-oauth", parts: ["test-account", scope])))
            }, codexCredentialsProvider: { .success((token, scope)) },
            claudeStatuslinePath: root.appendingPathComponent("missing-claude").path,
            geminiCredentialsProvider: {
                .success(.init(accessToken: "gemini-test-token", refreshToken: nil,
                               expiresAt: nil, quotaSubject: "test-subject"))
            }, antigravityStatuslinePath: root.appendingPathComponent("missing").path,
            antigravityUsageProvider: { nil }, requestHandler: { [self] request in
                if request.url?.path.hasSuffix(":loadCodeAssist") == true {
                    return outcome(#"{"cloudaicompanionProject":"\#(scope)"}"#)
                }
                guard status == 200 else { return outcome("{}", status) }
                switch request.url?.host {
                case "api.anthropic.com": return outcome(#"{"five_hour":{"utilization":31}}"#)
                case "chatgpt.com":
                    return outcome(#"{"rate_limit":{"primary_window":{"used_percent":57,"reset_at":\#(reset)}}}"#)
                default:
                    return outcome(#"{"buckets":[{"modelId":"gemini-pro","window":"5h","remainingFraction":0.25,"resetTime":"2099-01-01T00:00:00Z"}]}"#)
                }
            })
        }

        let first = make(200, token: token)
        _ = refresh(first)
        let cached = make(429, token: token)
        XCTAssertEqual(cached.codex.primary.percent, 57)
        _ = refresh(cached)
        for (original, restored) in zip([first.claude, first.codex, first.gemini],
                                       [cached.claude, cached.codex, cached.gemini]) {
            XCTAssertNotNil(original.primary.percent)
            XCTAssertEqual(restored.primary.percent, original.primary.percent)
            XCTAssertNotNil(restored.quotaOwnerID)
            XCTAssertEqual(restored.quotaOwnerID, original.quotaOwnerID)
            XCTAssertEqual(try XCTUnwrap(restored.fetchedAt).timeIntervalSince1970,
                           try XCTUnwrap(original.fetchedAt).timeIntervalSince1970, accuracy: 0.001)
            XCTAssertTrue(restored.isCached)
            XCTAssertTrue(restored.error?.contains("429") == true)
        }

        let forbidden = refresh(make(403, token: token)).gemini
        XCTAssertNil(forbidden.accounts)
        XCTAssertFalse(forbidden.quota.hasWindows)
        XCTAssertNil(forbidden.error)

        let switched = make(429, token: token, scope: "second")
        XCTAssertNil(switched.codex.primary.percent)
        _ = refresh(switched)
        XCTAssertNil(switched.claude.primary.percent)
        XCTAssertNil(switched.codex.primary.percent)
        XCTAssertNil(switched.gemini.primary.percent)
        for other in [try jwt(["sub": "another-user"]), token + "-rotated", "unknown"] {
            let replaced = make(429, token: other)
            XCTAssertNil(replaced.codex.primary.percent)
            _ = refresh(replaced)
            XCTAssertNil(replaced.codex.primary.percent)
        }
    }

    func testSwitchingScopeWithTheSameOpaqueCredentialCannotReuseMemory() {
        let key = "GOOGLE_CLOUD_PROJECT"
        let previous = ProcessInfo.processInfo.environment[key]
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        var scope = "first"
        setenv(key, scope, 1)
        let fetcher = UsageFetcher(claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .success(("opaque", scope)) },
            geminiCredentialsProvider: { .success(.init(accessToken: "opaque", refreshToken: nil, expiresAt: nil)) },
            antigravityStatuslinePath: root.appendingPathComponent("none").path,
            antigravityUsageProvider: { nil }, requestHandler: { [self] request in
                guard scope == "first" else { return outcome("{}", 429) }
                if request.url?.host == "chatgpt.com" {
                    return outcome(#"{"rate_limit":{"primary_window":{"used_percent":53}}}"#)
                }
                return outcome(#"{"buckets":[{"modelId":"gemini-pro","window":"5h","remainingFraction":0.25,"resetTime":"2099-01-01T00:00:00Z"}]}"#)
            })
        _ = refresh(fetcher)
        XCTAssertEqual(fetcher.codex.primary.percent, 53)
        XCTAssertEqual(fetcher.gemini.primary.percent, 75)
        scope = "second"
        setenv(key, scope, 1)
        _ = refresh(fetcher)
        XCTAssertNil(fetcher.codex.primary.percent)
        XCTAssertNil(fetcher.gemini.primary.percent)
    }

    func testSwitchingAutomaticCodexAccountsCannotReuseOldWindowOrPool() throws {
        let firstToken = try jwt(["sub": "person-a"])
        let secondToken = try jwt(["sub": "person-b"])
        var token = firstToken
        let fetcher = UsageFetcher(claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .success((token, "shared-team")) },
            geminiCredentialsProvider: { nil }, antigravityStatuslinePath: root.appendingPathComponent("none").path,
            antigravityUsageProvider: { nil },
            requestHandler: { [self] request in
                request.value(forHTTPHeaderField: "Authorization") == "Bearer \(firstToken)"
                    ? outcome(#"{"rate_limit":{"primary_window":{"used_percent":87}},"credits":{"balance":"20"}}"#)
                    : outcome("{}", 429)
            })
        let original = try XCTUnwrap(refresh(fetcher).codex.accounts?.first)
        XCTAssertEqual(original.usage.primary.percent, 87)
        token = secondToken
        let switched = try XCTUnwrap(refresh(fetcher).codex.accounts?.first)
        XCTAssertNotEqual(switched.id, original.id, "Workspace ID alone is not an account identity")
        XCTAssertNil(switched.usage.primary.percent)
        XCTAssertNil(switched.usage.creditBalance)
        XCTAssertFalse(switched.usage.isCached)
    }

    func testMultiHostQuotasDeduplicateOnlyByAccountAndKeepUnknownMachinesSeparate() throws {
        let now = Date()
        let clusterKey = try ClusterCrypto.clusterKey(ClusterCredentials(nodeID: "test", nodeName: "test",
            clusterID: "c", clusterSecret: Data(repeating: 42, count: 32).base64EncodedString(), timezone: nil))
        func known(_ subject: String, _ pct: Double, _ age: Double) -> AgentStatus {
            var status = AgentStatus()
            let identity = QuotaIdentity.account("codex-oauth", parts: [subject, "workspace"])!
            let usage = ProviderUsage(primary: UsageWindow(percent: pct), fetchedAt: now.addingTimeInterval(-age))
            status.accounts = [QuotaAccount(id: ClusterCrypto.protectedQuotaID(identity, clusterKey: clusterKey),
                                             label: "Pro", usage: usage)]
            status.quota = usage
            return status
        }
        func peer(_ id: String, _ codex: AgentStatus, _ gemini: AgentStatus?) -> ClusterLiveStatus {
            ClusterLiveStatus(nodeID: id, nodeName: "Same Name", observedAt: now,
                              claude: AgentStatus(), codex: codex, gemini: gemini)
        }
        let nodes = [
            peer("a", known("work", 80, 15), AgentStatus(primary: UsageWindow(percent: 19))),
            peer("b", known("personal", 32, 20), AgentStatus(primary: UsageWindow(percent: 91))),
            peer("c", known("work", 42, 70), nil),
            peer("d", AgentStatus(primary: UsageWindow(percent: 59)), nil),
        ]
        let synced = try ClusterCrypto.decoder.decode([ClusterLiveStatus].self,
                                                       from: ClusterCrypto.encoder.encode(nodes))
        let codex = try XCTUnwrap(ClusterManager.mergeAccounts(
            ClusterManager.quotaObservations("codex", from: synced), now: now))
        XCTAssertEqual(codex.count, 3)
        XCTAssertEqual(Set(codex.compactMap(\.usage.primary.percent)), Set([80, 32, 59]))
        XCTAssertEqual(codex.filter { $0.unidentified == true }.count, 1)
        XCTAssertEqual(codex.first(where: { $0.usage.primary.percent == 80 })?.sourceNode, "Same Name")
        let gemini = try XCTUnwrap(ClusterManager.mergeAccounts(
            ClusterManager.quotaObservations("gemini", from: synced), now: now))
        XCTAssertEqual(gemini.count, 2)
        XCTAssertEqual(Set(gemini.map(\.id)).count, 2)
        XCTAssertTrue(gemini.allSatisfy { $0.unidentified == true })
    }

    func testQuotaAccountNormalizesAndDropsMalformedEmailsOnInitAndDecode() throws {
        let initialized = QuotaAccount(id: "auto-abc123", label: "Account ABC123",
                                       usage: ProviderUsage(), email: "  User@Example.Test \n")
        XCTAssertEqual(initialized.email, "user@example.test")
        let invalidInit = QuotaAccount(id: "auto-abc123", label: "Account ABC123",
                                       usage: ProviderUsage(), email: "not-an-email")
        XCTAssertNil(invalidInit.email)
        let unidentifiedInit = QuotaAccount(id: "node-abc123", label: "Mac",
                                            usage: ProviderUsage(), unidentified: true, email: "user@example.test")
        XCTAssertNil(unidentifiedInit.email)

        let baseUsage = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try ClusterCrypto.encoder.encode(ProviderUsage())
        ) as? [String: Any])
        let validPayload = try JSONSerialization.data(withJSONObject: [
            "id": "auto-abc123", "label": "Account ABC123", "usage": baseUsage, "email": "  Upper@Example.Test ",
        ])
        let decodedValid = try ClusterCrypto.decoder.decode(QuotaAccount.self, from: validPayload)
        XCTAssertEqual(decodedValid.email, "upper@example.test")

        let unidentifiedPayload = try JSONSerialization.data(withJSONObject: [
            "id": "node-abc123", "label": "Mac", "unidentified": true, "usage": baseUsage, "email": "user@example.test",
        ])
        let decodedUnidentified = try ClusterCrypto.decoder.decode(QuotaAccount.self, from: unidentifiedPayload)
        XCTAssertNil(decodedUnidentified.email)

        for malformed in ["bad@", "no-at", "a@b@c", "with space@example.test", ""] {
            let payload = try JSONSerialization.data(withJSONObject: [
                "id": "auto-abc123", "label": "Account ABC123", "usage": baseUsage, "email": malformed,
            ])
            let decoded = try ClusterCrypto.decoder.decode(QuotaAccount.self, from: payload)
            XCTAssertNil(decoded.email, "Malformed email \(malformed) must decode to nil")
        }

        let baseLive = CloudSync.Payload.live(status: ClusterLiveStatus(
            nodeID: "peer-a",
            nodeName: "Peer A",
            observedAt: Date(timeIntervalSince1970: 1_797_150_000),
            claude: AgentStatus(accounts: [QuotaAccount(id: "auto-abc123", label: "Account ABC123",
                                                        usage: ProviderUsage(), email: "ok@example.test")]),
            codex: AgentStatus()
        ))
        let baseLiveJSON = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try ClusterCrypto.encoder.encode(baseLive)
        ) as? [String: Any])
        let nonStringValues: [Any] = [42, true, ["a@example.test"], ["nested": "a@example.test"]]
        for badValue in nonStringValues {
            let accountObj: [String: Any] = [
                "id": "auto-abc123", "label": "Account ABC123", "usage": baseUsage, "email": badValue,
            ]
            let payload = try JSONSerialization.data(withJSONObject: accountObj)
            let decoded = try ClusterCrypto.decoder.decode(QuotaAccount.self, from: payload)
            XCTAssertNil(decoded.email)

            var mutatedLive = baseLiveJSON
            var liveBody = try XCTUnwrap(mutatedLive["live"] as? [String: Any])
            var statusObj = try XCTUnwrap(liveBody["status"] as? [String: Any])
            var claudeObj = try XCTUnwrap(statusObj["claude"] as? [String: Any])
            claudeObj["accounts"] = [accountObj]
            statusObj["claude"] = claudeObj
            liveBody["status"] = statusObj
            mutatedLive["live"] = liveBody
            let livePayload = try JSONSerialization.data(withJSONObject: mutatedLive)
            let decodedLive = try ClusterCrypto.decoder.decode(CloudSync.Payload.self, from: livePayload)
            guard case let .live(live) = decodedLive else {
                XCTFail("Expected CloudSync.Payload.live")
                return
            }
            XCTAssertEqual(live.claude.accounts?.count, 1)
            XCTAssertNil(live.claude.accounts?.first?.email)
        }
    }

    func testMergeAccountsNeverAttachesEmailToUnidentifiedAndUsesDeterministicFallbackOrder() throws {
        let now = Date()
        func account(id: String = "auto-same", label: String = "Account SAME", pct: Double,
                     age: Double, unidentified: Bool? = nil, sourceNode: String? = nil, email: String?) -> AgentStatus {
            let usage = ProviderUsage(primary: UsageWindow(percent: pct), fetchedAt: now.addingTimeInterval(-age))
            var status = AgentStatus()
            status.accounts = [QuotaAccount(id: id, label: label, usage: usage,
                                            unidentified: unidentified, sourceNode: sourceNode, email: email)]
            status.quota = usage
            return status
        }

        // Unidentified row with same ID must not steal or attach an identified account's email.
        let collided = try XCTUnwrap(ClusterManager.mergeAccounts([
            (now, account(pct: 20, age: 60, sourceNode: "PeerA", email: "known@example.test")),
            (now, account(pct: 80, age: 5, unidentified: true, sourceNode: "PeerB", email: nil)),
        ], now: now))
        XCTAssertEqual(collided.count, 1)
        XCTAssertNil(collided.first?.unidentified)
        XCTAssertEqual(collided.first?.usage.primary.percent, 20)
        XCTAssertEqual(collided.first?.email, "known@example.test")

        // Via quotaObservations, an unidentified row is isolated under its own node ID without email.
        let peerA = ClusterLiveStatus(nodeID: "node-a", nodeName: "PeerA", observedAt: now,
                                      claude: account(pct: 20, age: 60, email: "known@example.test"),
                                      codex: AgentStatus())
        let peerB = ClusterLiveStatus(nodeID: "node-b", nodeName: "PeerB", observedAt: now,
                                      claude: account(pct: 80, age: 5, unidentified: true, email: nil),
                                      codex: AgentStatus())
        let separated = try XCTUnwrap(ClusterManager.mergeAccounts(
            ClusterManager.quotaObservations("claude", from: [peerA, peerB]), now: now))
        XCTAssertEqual(separated.count, 2)
        let unidentifiedRow = try XCTUnwrap(separated.first { $0.unidentified == true })
        XCTAssertNil(unidentifiedRow.email)
        XCTAssertEqual(unidentifiedRow.usage.primary.percent, 80)

        // Swapping remote peers picks the newest valid email deterministically.
        let legacy = (now, account(pct: 90, age: 5, sourceNode: "Legacy", email: nil))
        let olderPeer = (now, account(pct: 40, age: 60, sourceNode: "PeerOld", email: "old@example.test"))
        let newerPeer = (now, account(pct: 50, age: 20, sourceNode: "PeerNew", email: "new@example.test"))
        let order1 = try XCTUnwrap(ClusterManager.mergeAccounts([legacy, olderPeer, newerPeer], now: now)?.first)
        let order2 = try XCTUnwrap(ClusterManager.mergeAccounts([legacy, newerPeer, olderPeer], now: now)?.first)
        XCTAssertEqual(order1.email, "new@example.test")
        XCTAssertEqual(order2.email, "new@example.test")

        // Equal timestamps break ties deterministically by sourceNode then email.
        let tieA = (now, account(pct: 40, age: 20, sourceNode: "Alpha", email: "b@example.test"))
        let tieB = (now, account(pct: 50, age: 20, sourceNode: "Beta", email: "a@example.test"))
        let tie1 = try XCTUnwrap(ClusterManager.mergeAccounts([legacy, tieA, tieB], now: now)?.first)
        let tie2 = try XCTUnwrap(ClusterManager.mergeAccounts([legacy, tieB, tieA], now: now)?.first)
        XCTAssertEqual(tie1.email, "b@example.test")
        XCTAssertEqual(tie2.email, "b@example.test")

        // Local Mac's email wins when includesLocalLast is true.
        let localRow = (now, account(pct: 30, age: 90, sourceNode: "Local", email: "local@example.test"))
        let withLocal = try XCTUnwrap(ClusterManager.mergeAccounts(
            [legacy, newerPeer, localRow], now: now, includesLocalLast: true)?.first)
        XCTAssertEqual(withLocal.email, "local@example.test")

        // Identical error observations with fetchedAt == nil must keep the newer observedAt's email,
        // and completely tied same-name nodes must break ties deterministically regardless of input order.
        func errorRow(observedAt: Date, sourceNode: String, email: String?) -> (Date, AgentStatus) {
            let usage = ProviderUsage(error: "429")
            var status = AgentStatus()
            status.accounts = [QuotaAccount(id: "auto-err", label: "Account ERR", usage: usage,
                                            sourceNode: sourceNode, email: email)]
            status.quota = usage
            return (observedAt, status)
        }
        let olderErr = errorRow(observedAt: now.addingTimeInterval(-60), sourceNode: "Alpha", email: "old@example.test")
        let newerErr = errorRow(observedAt: now.addingTimeInterval(-5), sourceNode: "Beta", email: "new@example.test")
        let errOrder1 = try XCTUnwrap(ClusterManager.mergeAccounts([olderErr, newerErr], now: now)?.first)
        let errOrder2 = try XCTUnwrap(ClusterManager.mergeAccounts([newerErr, olderErr], now: now)?.first)
        XCTAssertEqual(errOrder1.email, "new@example.test")
        XCTAssertEqual(errOrder2.email, "new@example.test")

        let tiedErr1 = errorRow(observedAt: now, sourceNode: "Same", email: "a@example.test")
        let tiedErr2 = errorRow(observedAt: now, sourceNode: "Same", email: "b@example.test")
        let tiedOrder1 = try XCTUnwrap(ClusterManager.mergeAccounts([tiedErr1, tiedErr2], now: now)?.first)
        let tiedOrder2 = try XCTUnwrap(ClusterManager.mergeAccounts([tiedErr2, tiedErr1], now: now)?.first)
        XCTAssertEqual(tiedOrder1.email, "a@example.test")
        XCTAssertEqual(tiedOrder2.email, "a@example.test")
    }

    func testRemoteOnlyAccountShowsSyncedEmailAndFallsBackToLabelForOlderPeer() throws {
        let now = Date()
        let remoteAgyID = "auto-111111"
        let legacyPeerID = "auto-222222"
        let localCLIID = "auto-333333"

        let remoteAgy = QuotaAccount(
            id: remoteAgyID,
            label: QuotaIdentity.automaticLabel(remoteAgyID, product: "Antigravity"),
            usage: ProviderUsage(weekly: UsageWindow(percent: 45), fetchedAt: now),
            email: " Remote@Example.Test "
        )
        let legacyPeer = QuotaAccount(
            id: legacyPeerID,
            label: QuotaIdentity.automaticLabel(legacyPeerID),
            usage: ProviderUsage(primary: UsageWindow(percent: 60), fetchedAt: now),
            email: nil
        )
        let localCLI = QuotaAccount(
            id: localCLIID,
            label: QuotaIdentity.automaticLabel(localCLIID, product: "Gemini CLI"),
            usage: ProviderUsage(primary: UsageWindow(percent: 25), fetchedAt: now),
            email: "local@example.test"
        )

        let remoteWire = try ClusterCrypto.encoder.encode(AgentStatus(accounts: [remoteAgy]))
        let remoteDecoded = try ClusterCrypto.decoder.decode(AgentStatus.self, from: remoteWire)
        let mergedGemini = try XCTUnwrap(ClusterManager.mergeAccounts([
            (now, remoteDecoded),
            (now, AgentStatus(accounts: [localCLI])),
        ], now: now))
        XCTAssertEqual(mergedGemini.first?.id, remoteAgyID)
        XCTAssertEqual(mergedGemini.first?.displayName, "remote@example.test")

        let owner = UsagePresentation.QuotaOwner(mergedGemini.first, among: mergedGemini)
        XCTAssertEqual(owner.heading, "remote@example.test")
        XCTAssertNil(owner.identityCaption)
        var geminiStatus = AgentStatus()
        geminiStatus.accounts = mergedGemini
        XCTAssertEqual(CompactPopoverView.quotaIdentity(geminiStatus, localEmail: nil).heading,
                       "remote@example.test")
        XCTAssertEqual(CompactPopoverView.accountLabel(mergedGemini.last!, among: mergedGemini),
                       "Gemini CLI · local@example.test")

        let mergedLegacy = try XCTUnwrap(ClusterManager.mergeAccounts([
            (now, AgentStatus(accounts: [legacyPeer])),
        ], now: now))
        XCTAssertNil(mergedLegacy.first?.email)
        XCTAssertEqual(mergedLegacy.first?.displayName, QuotaIdentity.automaticLabel(legacyPeerID))
        let legacyOwner = UsagePresentation.QuotaOwner(mergedLegacy.first, among: mergedLegacy)
        XCTAssertEqual(legacyOwner.heading, QuotaIdentity.automaticLabel(legacyPeerID))
    }

    func testGeminiCLIExtractsVerifiedGoogleEmailAndIgnoresUnverifiedOrForeignIssuer() throws {
        func fetchEmail(claims: [String: Any]) throws -> (credEmail: String?, accountEmail: String?) {
            let credsData = try JSONSerialization.data(withJSONObject: [
                "access_token": "gemini-secret-token",
                "id_token": try jwt(claims),
            ])
            let parsed = try UsageFetcher.geminiCredentials(fileData: credsData).get()
            let fetcher = UsageFetcher(
                claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
                codexCredentialsProvider: { .failure(.missingCodexFile) },
                claudeConfigProvider: { nil },
                claudeStatuslinePath: root.appendingPathComponent("missing").path,
                geminiCredentialsProvider: { .success(parsed) },
                antigravityStatuslinePath: root.appendingPathComponent("missing-agy").path,
                antigravityUsageProvider: { nil },
                requestHandler: { [self] request in
                    if request.url?.path.hasSuffix(":loadCodeAssist") == true {
                        return outcome(#"{"cloudaicompanionProject":"proj-1"}"#)
                    }
                    return outcome(#"{"buckets":[{"modelId":"gemini-pro","remainingFraction":0.6}]}"#)
                }
            )
            let snapshot = refresh(fetcher)
            return (parsed.email, snapshot.gemini.accounts?.first?.email)
        }

        let valid = try fetchEmail(claims: [
            "iss": "https://accounts.google.com",
            "sub": "sub-1",
            "email": " Gemini.CLI@Example.Test ",
            "email_verified": true,
        ])
        XCTAssertEqual(valid.credEmail, "gemini.cli@example.test")
        XCTAssertEqual(valid.accountEmail, "gemini.cli@example.test")

        let bareIssuer = try fetchEmail(claims: [
            "iss": "accounts.google.com",
            "sub": "sub-2",
            "email": "bare@example.test",
        ])
        XCTAssertEqual(bareIssuer.credEmail, "bare@example.test")
        XCTAssertEqual(bareIssuer.accountEmail, "bare@example.test")

        let unverified = try fetchEmail(claims: [
            "iss": "https://accounts.google.com",
            "sub": "sub-3",
            "email": "unverified@example.test",
            "email_verified": false,
        ])
        XCTAssertNil(unverified.credEmail)
        XCTAssertNil(unverified.accountEmail)

        let foreign = try fetchEmail(claims: [
            "iss": "https://evil.example.test",
            "sub": "sub-4",
            "email": "foreign@example.test",
            "email_verified": true,
        ])
        XCTAssertNil(foreign.credEmail)
        XCTAssertNil(foreign.accountEmail)
    }

    func testUsagePlanNormalizeCoversProvidersAndRejectsInvalidValues() {
        // Claude
        XCTAssertEqual(UsagePlan.normalize("claude_pro"), "Pro")
        XCTAssertEqual(UsagePlan.normalize("claude_max"), "Max")
        XCTAssertEqual(UsagePlan.normalize("claude_max", rateLimitTier: "default_claude_max_5x"), "Max 5x")
        XCTAssertEqual(UsagePlan.normalize("claude_max", rateLimitTier: "default_claude_max_20x"), "Max 20x")
        XCTAssertEqual(UsagePlan.normalize(nil, rateLimitTier: "default_claude_max_5x"), "Max 5x")
        XCTAssertEqual(UsagePlan.normalize(nil, rateLimitTier: "default_claude_max_20x"), "Max 20x")
        XCTAssertNil(UsagePlan.normalize("default_claude_ai"))
        XCTAssertEqual(UsagePlan.normalize("default_claude_ai", rateLimitTier: "default_claude_max_20x"), "Max 20x")

        // Codex
        XCTAssertEqual(UsagePlan.normalize("plus"), "Plus")
        XCTAssertEqual(UsagePlan.normalize("pro"), "Pro")
        XCTAssertEqual(UsagePlan.normalize("prolite"), "Pro Lite")
        XCTAssertEqual(UsagePlan.normalize("chatgpt_pro_lite"), "Pro Lite")
        XCTAssertEqual(UsagePlan.normalize("team"), "Team")
        XCTAssertEqual(UsagePlan.normalize("enterprise"), "Enterprise")
        XCTAssertEqual(UsagePlan.normalize("business"), "Business")
        XCTAssertEqual(UsagePlan.normalize("edu"), "Edu")
        XCTAssertEqual(UsagePlan.normalize("go"), "Go")
        XCTAssertEqual(UsagePlan.normalize("free"), "Free")

        // Gemini
        XCTAssertEqual(UsagePlan.normalize("Google AI Pro"), "Pro")
        XCTAssertEqual(UsagePlan.normalize("Google AI Ultra"), "Ultra")
        XCTAssertEqual(UsagePlan.normalize("g1-pro-tier"), "Pro")
        XCTAssertEqual(UsagePlan.normalize("free-tier"), "Free")
        XCTAssertEqual(UsagePlan.normalize("standard-tier"), "Standard")
        XCTAssertNil(UsagePlan.normalize("legacy-tier"))

        // Reject emails, control characters, overly long strings, and opaque IDs
        for invalid in [
            "", "   ", "user@example.test", "pro\0injected",
            String(repeating: "a", count: 49),
            "default", "unknown", "none", "legacy", "null", "org_internal_1234",
        ] {
            XCTAssertNil(UsagePlan.normalize(invalid), "Expected nil for \(invalid)")
        }
    }

    func testClaudePlanExtractionFromKeychainConfigAndResponse() throws {
        // Keychain subscriptionType + rateLimitTier
        let keychainData = Data(#"{"claudeAiOauth":{"accessToken":"tok","accountUuid":"u1","organizationUuid":"o1","subscriptionType":"max","rateLimitTier":"default_claude_max_20x"}}"#.utf8)
        let cred = try XCTUnwrap(UsageFetcher.claudeCredential(keychainData))
        XCTAssertEqual(cred.plan, "Max 20x")

        // ~/.claude.json oauthAccount matching ownerID only
        let configData = Data(#"{"oauthAccount":{"accountUuid":"u1","organizationUuid":"o1","emailAddress":"me@example.test","organizationType":"claude_pro"}}"#.utf8)
        let matchingOwner = try XCTUnwrap(QuotaIdentity.account("claude-oauth", parts: ["u1", "o1"]))
        let wrongOwner = try XCTUnwrap(QuotaIdentity.account("claude-oauth", parts: ["u2", "o1"]))
        XCTAssertEqual(UsageFetcher.claudePlan(ownerID: matchingOwner, config: configData), "Pro")
        XCTAssertNil(UsageFetcher.claudePlan(ownerID: wrongOwner, config: configData))
        XCTAssertNil(UsageFetcher.claudePlan(ownerID: nil, config: configData))

        // Fetcher prefers API organization plan, then config plan, then credential plan
        let configOnlyFetcher = UsageFetcher(
            claudeCredentialProvider: {
                .success(.init(token: "tok", expiresAt: nil, quotaOwnerID: matchingOwner, plan: "Max 5x"))
            },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { configData },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("missing").path,
            antigravityUsageProvider: { nil },
            requestHandler: { [self] _ in
                outcome(#"{"five_hour":{"utilization":15},"account":{"uuid":"u1"},"organization":{"uuid":"o1"}}"#)
            }
        )
        let fromConfig = refresh(configOnlyFetcher)
        XCTAssertEqual(fromConfig.claude.accounts?.first?.plan, "Pro")
        XCTAssertEqual(fromConfig.claude.plan, "Pro")

        // Mismatched credential owner must not leak credential.plan onto another org's usage
        let mismatchedFetcher = UsageFetcher(
            claudeCredentialProvider: {
                .success(.init(token: "tok", expiresAt: nil, quotaOwnerID: wrongOwner, plan: "Max 20x"))
            },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("missing").path,
            antigravityUsageProvider: { nil },
            requestHandler: { [self] _ in
                outcome(#"{"five_hour":{"utilization":15},"account":{"uuid":"u1"},"organization":{"uuid":"o1"}}"#)
            }
        )
        XCTAssertNil(refresh(mismatchedFetcher).claude.accounts?.first?.plan)
    }

    func testCodexPlanExtractionFromUsageResponseAndJWTFallback() throws {
        // Direct wham/usage plan_type
        let usage = UsageFetcher.codexUsage([
            "plan_type": "plus",
            "rate_limit": ["primary_window": ["used_percent": 12]],
        ], fetchedAt: Date())
        XCTAssertEqual(usage.plan, "Plus")

        // JWT chatgpt_plan_type fallback when wham/usage omits plan_type
        let token = try jwt([
            "sub": "codex-user-1",
            "https://api.openai.com/profile": ["email": "codex@example.test"],
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "codex-user-1",
                "chatgpt_account_id": "ws-1",
                "chatgpt_plan_type": "prolite",
            ],
        ])
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .success((token, "ws-1")) },
            claudeConfigProvider: { nil },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("missing").path,
            antigravityUsageProvider: { nil },
            requestHandler: { [self] _ in
                outcome(#"{"user_id":"codex-user-1","account_id":"ws-1","rate_limit":{"primary_window":{"used_percent":25}}}"#)
            }
        )
        let snapshot = refresh(fetcher)
        XCTAssertEqual(snapshot.codex.accounts?.first?.plan, "Pro Lite")
        XCTAssertEqual(snapshot.codex.accounts?.first?.status.quota.plan, "Pro Lite")
    }

    func testAntigravityPlanExtractionAndOwnerBoundStatuslineCarryOver() throws {
        let matchingFile = try write("agy-match.json", [
            "email": "agy@example.test",
            "plan_tier": "Google AI Pro",
            "quota": ["gemini-5h": ["remaining_fraction": 0.5]],
        ])
        let matchingOwner = try XCTUnwrap(QuotaIdentity.antigravity(email: "agy@example.test"))
        let otherOwner = try XCTUnwrap(QuotaIdentity.antigravity(email: "other@example.test"))
        XCTAssertEqual(UsageFetcher.cachedAntigravityPlan(forOwnerID: matchingOwner, path: matchingFile.path), "Pro")
        XCTAssertNil(UsageFetcher.cachedAntigravityPlan(forOwnerID: otherOwner, path: matchingFile.path))

        // Live agy usage --json without plan_tier carries plan from statusline ONLY when email matches
        func runWithLogin(_ email: String) -> QuotaAccount? {
            let fetcher = UsageFetcher(
                claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
                codexCredentialsProvider: { .failure(.missingCodexFile) },
                claudeConfigProvider: { nil },
                geminiCredentialsProvider: { nil },
                antigravityStatuslinePath: matchingFile.path,
                antigravityUsageProvider: {
                    Data(#"{"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[{"id":"gemini-5h","remaining_fraction":0.7}]}]}}}"#.utf8)
                },
                antigravityLoginProvider: {
                    Data("Signed in as \(email) (Google OAuth).".utf8)
                }
            )
            return refresh(fetcher).gemini.accounts?.first
        }

        XCTAssertEqual(runWithLogin("agy@example.test")?.plan, "Pro")
        XCTAssertNil(runWithLogin("other@example.test")?.plan, "Must never borrow plan_tier across different emails")
    }

    func testQuotaAccountPlanBackwardCompatibilityAndRoundTrip() throws {
        // Legacy JSON without "plan" decodes cleanly with plan == nil
        let legacyJSON = Data("""
        {
          "id": "auto-abc123",
          "label": "Account ABC123",
          "usage": {
            "primary": {"percent": 20},
            "weekly": {},
            "scopedLimits": [],
            "isCached": false
          }
        }
        """.utf8)
        let decodedLegacy = try ClusterCrypto.decoder.decode(QuotaAccount.self, from: legacyJSON)
        XCTAssertNil(decodedLegacy.plan)
        XCTAssertNil(decodedLegacy.usage.plan)
        XCTAssertEqual(decodedLegacy.usage.primary.percent, 20)

        // Round-trip with plan == "Ultra"
        let account = QuotaAccount(
            id: "auto-abc123",
            label: "Account ABC123",
            usage: ProviderUsage(primary: .init(percent: 15)),
            email: "ultra@example.test",
            plan: "Google AI Ultra"
        )
        XCTAssertEqual(account.plan, "Ultra")
        XCTAssertEqual(account.status.quota.plan, "Ultra")
        let encoded = try ClusterCrypto.encoder.encode(account)
        let roundTripped = try ClusterCrypto.decoder.decode(QuotaAccount.self, from: encoded)
        XCTAssertEqual(roundTripped.plan, "Ultra")
        XCTAssertEqual(roundTripped.usage.plan, "Ultra")
        XCTAssertEqual(roundTripped.status.quota.plan, "Ultra")

        // Unidentified account clears plan on init and decode
        let unidentified = QuotaAccount(
            id: "node-abc123",
            label: "Mac",
            usage: ProviderUsage(primary: .init(percent: 15), plan: "Pro"),
            unidentified: true,
            plan: "Pro"
        )
        XCTAssertNil(unidentified.plan)
        XCTAssertNil(unidentified.usage.plan)
    }

    func testMergeAccountsPreservesPlanClearsUnidentifiedAndUsesLocalEmailHints() throws {
        let now = Date()
        let rawOwner = try XCTUnwrap(QuotaIdentity.antigravity(email: "chyi@example.test"))
        let protectedID = ClusterCrypto.protectedQuotaID(rawOwner)
        let label = QuotaIdentity.automaticLabel(protectedID, product: "Antigravity")

        // Remote node ("Chyi's iMac") reports newer quota with missing email and no plan
        let remoteAccount = QuotaAccount(
            id: protectedID,
            label: label,
            usage: ProviderUsage(primary: .init(percent: 45), fetchedAt: now.addingTimeInterval(-5)),
            sourceNode: "Chyi s iMac",
            email: nil,
            plan: nil
        )
        // Older peer observation carries plan
        let peerWithPlan = QuotaAccount(
            id: protectedID,
            label: label,
            usage: ProviderUsage(primary: .init(percent: 30), fetchedAt: now.addingTimeInterval(-120)),
            sourceNode: "MacBook Pro",
            email: nil,
            plan: "Ultra"
        )
        let merged = try XCTUnwrap(ClusterManager.mergeAccounts(
            [
                (now, AgentStatus(accounts: [remoteAccount])),
                (now, AgentStatus(accounts: [peerWithPlan])),
            ],
            now: now,
            localEmailHints: [protectedID: "chyi@example.test"]
        )?.first)
        XCTAssertEqual(merged.usage.primary.percent, 45)
        XCTAssertEqual(merged.email, "chyi@example.test")
        XCTAssertEqual(merged.displayName, "chyi@example.test")
        XCTAssertEqual(merged.plan, "Ultra")
        XCTAssertEqual(merged.usage.plan, "Ultra")
        XCTAssertEqual(merged.status.quota.plan, "Ultra")

        // Unidentified account must never receive plan or local email hint
        let unidentifiedRemote = QuotaAccount(
            id: "node-112233",
            label: "Mac",
            usage: ProviderUsage(primary: .init(percent: 60), fetchedAt: now),
            unidentified: true,
            sourceNode: "Mac",
            email: nil,
            plan: "Pro"
        )
        let mergedUnidentified = try XCTUnwrap(ClusterManager.mergeAccounts(
            [(now, AgentStatus(accounts: [unidentifiedRemote]))],
            now: now,
            localEmailHints: ["node-112233": "should-not-apply@example.test"]
        )?.first)
        XCTAssertNil(mergedUnidentified.email)
        XCTAssertNil(mergedUnidentified.plan)
        XCTAssertNil(mergedUnidentified.usage.plan)

        // UsageFetcher.localEmailHints builds deterministic hints for Claude & Antigravity
        let claudeConfig = Data(#"{"oauthAccount":{"accountUuid":"u1","organizationUuid":"o1","emailAddress":"Claude@Example.Test"}}"#.utf8)
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { claudeConfig },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("missing").path,
            antigravityUsageProvider: { nil },
            antigravityLoginProvider: { Data("Signed in as chyi@example.test (Google OAuth).".utf8) }
        )
        _ = refresh(fetcher)
        let hints = fetcher.localEmailHints { ClusterCrypto.protectedQuotaID($0) }
        let expectedClaudeID = ClusterCrypto.protectedQuotaID(
            try XCTUnwrap(QuotaIdentity.account("claude-oauth", parts: ["u1", "o1"]))
        )
        XCTAssertEqual(hints["gemini"]?[protectedID], "chyi@example.test")
        XCTAssertEqual(hints["claude"]?[expectedClaudeID], "claude@example.test")
    }

    func testEarlyAntigravityEmailHintAndAccountsIsolation() throws {
        // 1. Early hint is available while agy usage --json is still blocked (before readUsage finishes).
        let enteredUsage = DispatchSemaphore(value: 0)
        let releaseUsage = DispatchSemaphore(value: 0)
        let rawOwner = try XCTUnwrap(QuotaIdentity.antigravity(email: "early@example.test"))
        let expectedID = ClusterCrypto.protectedQuotaID(rawOwner)
        let earlyFetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("missing-agy").path,
            antigravityUsageProvider: {
                enteredUsage.signal()
                _ = releaseUsage.wait(timeout: .now() + 5)
                return Data(#"{"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[{"id":"gemini-5h","remaining_fraction":0.5}]}]}}}"#.utf8)
            },
            antigravityLoginProvider: {
                Data("Signed in as early@example.test (Google OAuth).".utf8)
            }
        )
        let done = expectation(description: "early refresh finishes")
        earlyFetcher.refresh(force: true) { done.fulfill() }
        XCTAssertEqual(enteredUsage.wait(timeout: .now() + 5), .success)
        let earlyHints = earlyFetcher.localEmailHints { ClusterCrypto.protectedQuotaID($0) }
        XCTAssertEqual(earlyHints["gemini"]?[expectedID], "early@example.test")
        releaseUsage.signal()
        wait(for: [done], timeout: 5)

        // 2. Invalid accounts.json returns empty hints without reading claudeConfigProvider.
        var claudeConfigReads = 0
        let invalidFetcher = UsageFetcher(
            accounts: QuotaConfiguration(profiles: [:], invalid: true),
            claudeConfigProvider: {
                claudeConfigReads += 1
                return Data(#"{"oauthAccount":{"accountUuid":"u1","organizationUuid":"o1","emailAddress":"a@example.test"}}"#.utf8)
            }
        )
        XCTAssertTrue(invalidFetcher.localEmailHints { ClusterCrypto.protectedQuotaID($0) }.isEmpty)
        XCTAssertEqual(claudeConfigReads, 0)

        // 3. Explicit accounts.json profiles suppress default Claude/Antigravity hints.
        try write("c-prof", ["claudeAiOauth": ["accessToken": "tok"]])
        try write("g-prof", ["access_token": "tok"])
        let explicitAccounts = QuotaConfiguration.load(from: try write("explicit-accounts.json", [
            "claude": [profile("work-c", "c-prof")],
            "gemini": [profile("work-g", "g-prof")],
        ]))
        XCTAssertFalse(explicitAccounts.invalid)
        let explicitFetcher = UsageFetcher(
            accounts: explicitAccounts,
            claudeConfigProvider: {
                claudeConfigReads += 1
                return Data(#"{"oauthAccount":{"accountUuid":"u1","organizationUuid":"o1","emailAddress":"a@example.test"}}"#.utf8)
            },
            antigravityLoginProvider: { Data("Signed in as explicit@example.test (Google OAuth).".utf8) }
        )
        XCTAssertTrue(explicitFetcher.localEmailHints { ClusterCrypto.protectedQuotaID($0) }.isEmpty)
        XCTAssertEqual(claudeConfigReads, 0)
    }

    func testCodexJWTPlanFallbackRequiresMatchingWorkspaceAndWorksForNamedPoller() throws {
        let token = try jwt([
            "sub": "user-a",
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "user-a",
                "chatgpt_account_id": "ws-a",
                "chatgpt_plan_type": "plus",
            ],
        ])
        XCTAssertEqual(
            UsageFetcher.codexJWTPlan(token: token, requestAccount: "ws-a", responseUserID: "user-a", responseAccountID: "ws-a"),
            "Plus"
        )
        XCTAssertNil(
            UsageFetcher.codexJWTPlan(token: token, requestAccount: "ws-b", responseUserID: "user-a", responseAccountID: nil),
            "Must reject mismatched request workspace"
        )
        XCTAssertNil(
            UsageFetcher.codexJWTPlan(token: token, requestAccount: "ws-b", responseUserID: nil, responseAccountID: "ws-a"),
            "Must reject mismatched request workspace even when response workspace matches JWT"
        )
        XCTAssertNil(
            UsageFetcher.codexJWTPlan(token: token, requestAccount: "ws-a", responseUserID: "user-a", responseAccountID: "ws-b"),
            "Must reject mismatched response workspace"
        )
        XCTAssertNil(
            UsageFetcher.codexJWTPlan(token: token, requestAccount: "ws-a", responseUserID: "user-b", responseAccountID: "ws-a"),
            "Must reject mismatched response user"
        )

        // Named Codex AccountPoller receives JWT plan fallback when workspace matches and rejects when mismatched.
        try write("codex-match", ["tokens": ["access_token": token, "account_id": "ws-a"]])
        try write("codex-mismatch", ["tokens": ["access_token": token, "account_id": "ws-b"]])
        let accounts = QuotaConfiguration.load(from: try write("codex-accounts.json", [
            "codex": [profile("match", "codex-match"), profile("mismatch", "codex-mismatch")],
        ]))
        XCTAssertFalse(accounts.invalid)
        let missing = root.appendingPathComponent("missing-codex-test").path
        let fetcher = UsageFetcher(
            accounts: accounts,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeRefresher: { _ in false },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: missing,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: missing,
            antigravityUsageProvider: { nil },
            antigravityLoginProvider: { nil },
            requestHandler: { [self] request in
                let acct = request.value(forHTTPHeaderField: "ChatGPT-Account-Id") ?? ""
                return outcome(#"{"user_id":"user-a","account_id":"\#(acct)","rate_limit":{"primary_window":{"used_percent":20}}}"#)
            }
        )
        let snapshot = refresh(fetcher)
        let rows = try XCTUnwrap(snapshot.codex.accounts)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].plan, "Plus")
        XCTAssertNil(rows[1].plan)
    }

    func testNamedClaudeAccountPollerChecksOwnerBeforeCredentialPlanFallback() throws {
        try write("claude-match", ["claudeAiOauth": [
            "accessToken": "tok-match",
            "accountUuid": "u1",
            "organizationUuid": "o1",
            "subscriptionType": "max",
            "rateLimitTier": "default_claude_max_20x",
        ]])
        try write("claude-mismatch", ["claudeAiOauth": [
            "accessToken": "tok-mismatch",
            "accountUuid": "u2",
            "organizationUuid": "o2",
            "subscriptionType": "max",
            "rateLimitTier": "default_claude_max_20x",
        ]])
        let accounts = QuotaConfiguration.load(from: try write("claude-accounts.json", [
            "claude": [profile("match", "claude-match"), profile("mismatch", "claude-mismatch")],
        ]))
        XCTAssertFalse(accounts.invalid)
        let missing = root.appendingPathComponent("missing-claude-test").path
        let fetcher = UsageFetcher(
            accounts: accounts,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeRefresher: { _ in false },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: missing,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: missing,
            antigravityUsageProvider: { nil },
            antigravityLoginProvider: { nil },
            requestHandler: { [self] _ in
                outcome(#"{"five_hour":{"utilization":15},"account":{"uuid":"u1"},"organization":{"uuid":"o1"}}"#)
            }
        )
        let rows = try XCTUnwrap(refresh(fetcher).claude.accounts)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].plan, "Max 20x")
        XCTAssertNil(rows[1].plan, "Mismatched owner must not inherit credential.plan")
    }

    func testMergeAccountsTieBreakIsOrderIndependentForConflictingPlansAtEqualTimestamp() throws {
        let now = Date()
        let usageFree = ProviderUsage(primary: .init(percent: 40), plan: "Free", fetchedAt: now)
        let usagePlus = ProviderUsage(primary: .init(percent: 40), plan: "Plus", fetchedAt: now)
        let rowFree = QuotaAccount(id: "auto-tie", label: "Account TIE", usage: usageFree, sourceNode: "Peer", plan: "Free")
        let rowPlus = QuotaAccount(id: "auto-tie", label: "Account TIE", usage: usagePlus, sourceNode: "Peer", plan: "Plus")

        let mergedAB = try XCTUnwrap(ClusterManager.mergeAccounts([
            (now, AgentStatus(accounts: [rowFree])),
            (now, AgentStatus(accounts: [rowPlus])),
        ], now: now)?.first)
        let mergedBA = try XCTUnwrap(ClusterManager.mergeAccounts([
            (now, AgentStatus(accounts: [rowPlus])),
            (now, AgentStatus(accounts: [rowFree])),
        ], now: now)?.first)
        XCTAssertEqual(mergedAB.plan, mergedBA.plan)
        XCTAssertEqual(mergedAB.usage.plan, mergedBA.usage.plan)
        XCTAssertEqual(mergedAB.plan, "Free")
    }

    func testCachedAntigravityPlanRejectsStaleAndFutureStatuslineFiles() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let file = try write("agy-plan-freshness.json", [
            "email": "agy@example.test",
            "plan_tier": "Google AI Ultra",
        ])
        let owner = try XCTUnwrap(QuotaIdentity.antigravity(email: "agy@example.test"))

        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: file.path)
        XCTAssertEqual(UsageFetcher.cachedAntigravityPlan(forOwnerID: owner, path: file.path, now: now), "Ultra")

        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-(24 * 3600 + 1))], ofItemAtPath: file.path)
        XCTAssertNil(UsageFetcher.cachedAntigravityPlan(forOwnerID: owner, path: file.path, now: now))

        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(60)], ofItemAtPath: file.path)
        XCTAssertNil(UsageFetcher.cachedAntigravityPlan(forOwnerID: owner, path: file.path, now: now))
    }

    func testAgentStatusDecodeValidatesPlanAndPrimaryIsFiveHour() throws {
        let leaked = try JSONDecoder().decode(
            AgentStatus.self,
            from: Data(#"{"state":"idle","plan":"leak@example.test","primaryIsFiveHour":false}"#.utf8)
        )
        XCTAssertNil(leaked.plan)
        XCTAssertEqual(leaked.primaryIsFiveHour, false)

        let nonStringPlan = try JSONDecoder().decode(
            AgentStatus.self,
            from: Data(#"{"state":"idle","plan":123,"primaryIsFiveHour":"invalid"}"#.utf8)
        )
        XCTAssertNil(nonStringPlan.plan)
        XCTAssertNil(nonStringPlan.primaryIsFiveHour)

        let valid = try JSONDecoder().decode(
            AgentStatus.self,
            from: Data(#"{"state":"working","plan":"Ultra","primaryIsFiveHour":true}"#.utf8)
        )
        XCTAssertEqual(valid.plan, "Ultra")
        XCTAssertEqual(valid.primaryIsFiveHour, true)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var original = AgentStatus(
            state: "working",
            tokensToday: 4200,
            modelUsageToday: [ModelUsage(model: "claude-opus-4", tokens: 4200)],
            primary: UsageWindow(percent: 33, resetMinutes: 120, resetAt: now.addingTimeInterval(7200)),
            weekly: UsageWindow(percent: 55, resetMinutes: 5000, resetAt: now.addingTimeInterval(300_000)),
            scopedLimits: [ScopedLimit(id: "opus", title: "Opus", window: UsageWindow(percent: 60))],
            extraUsage: ExtraUsage(used: 12.5, limit: 100, percent: 12.5, unit: "USD"),
            creditBalance: 9.5,
            plan: "Max 20x",
            primaryIsFiveHour: true,
            costToday: 1.25,
            unpricedModels: ["custom-model"],
            needsInput: true,
            error: "temporary",
            usageFetchedAt: now,
            usageCached: true,
            accounts: [QuotaAccount(id: "work", label: "Work", usage: ProviderUsage(primary: .init(percent: 33)), plan: "Max 20x")]
        )
        let encoded = try ClusterCrypto.encoder.encode(original)
        let decoded = try ClusterCrypto.decoder.decode(AgentStatus.self, from: encoded)
        XCTAssertEqual(decoded, original)
        original.plan = nil
        XCTAssertNotEqual(decoded, original)
    }

    func testMergeAccountsPreservesPrimaryIsFiveHourAcrossMixedVersionPeers() throws {
        let now = Date()
        let olderLocal = QuotaAccount(
            id: "work-cli",
            label: "Work",
            usage: ProviderUsage(primary: .init(percent: 20), primaryIsFiveHour: false, fetchedAt: now.addingTimeInterval(-120)),
            sourceNode: "LocalMac"
        )
        let newerOldPeer = QuotaAccount(
            id: "work-cli",
            label: "Work",
            usage: ProviderUsage(primary: .init(percent: 35), primaryIsFiveHour: nil, fetchedAt: now.addingTimeInterval(-10)),
            sourceNode: "OlderPeer"
        )

        let merged = try XCTUnwrap(ClusterManager.mergeAccounts([
            (now, AgentStatus(accounts: [newerOldPeer])),
            (now, AgentStatus(accounts: [olderLocal])),
        ], now: now, includesLocalLast: true)?.first)
        XCTAssertEqual(merged.usage.primary.percent, 35)
        XCTAssertEqual(merged.usage.primaryIsFiveHour, false)

        // Also works deterministically when both rows come from remote peers.
        let remoteOnlyAB = try XCTUnwrap(ClusterManager.mergeAccounts([
            (now, AgentStatus(accounts: [newerOldPeer])),
            (now, AgentStatus(accounts: [olderLocal])),
        ], now: now, includesLocalLast: false)?.first)
        let remoteOnlyBA = try XCTUnwrap(ClusterManager.mergeAccounts([
            (now, AgentStatus(accounts: [olderLocal])),
            (now, AgentStatus(accounts: [newerOldPeer])),
        ], now: now, includesLocalLast: false)?.first)
        XCTAssertEqual(remoteOnlyAB.usage.primaryIsFiveHour, false)
        XCTAssertEqual(remoteOnlyBA.usage.primaryIsFiveHour, false)
    }

    func testUsagePlanRateLimitTierUsesExactTokens() {
        XCTAssertEqual(UsagePlan.normalize("claude_max", rateLimitTier: "default_claude_max_25x"), "Max")
        XCTAssertNil(UsagePlan.normalize(nil, rateLimitTier: "default_claude_max_25x"))
        XCTAssertEqual(UsagePlan.normalize("claude_max", rateLimitTier: "default_claude_max_120x"), "Max")
        XCTAssertNil(UsagePlan.normalize(nil, rateLimitTier: "default_claude_max_120x"))
        XCTAssertEqual(UsagePlan.normalize("claude_max", rateLimitTier: "default_claude_max_5x"), "Max 5x")
        XCTAssertEqual(UsagePlan.normalize("claude_max", rateLimitTier: "default_claude_max_20x"), "Max 20x")
    }

    func testQuotaAccountNormalizesOuterAndInnerPlanIndependently() throws {
        let fromInit = QuotaAccount(
            id: "work-gemini",
            label: "Work",
            usage: ProviderUsage(primary: .init(percent: 10), plan: "Ultra"),
            plan: "unknown_tier"
        )
        XCTAssertEqual(fromInit.plan, "Ultra")
        XCTAssertEqual(fromInit.usage.plan, "Ultra")

        let json = Data(#"{"id":"work-gemini","label":"Work","plan":"unknown_tier","usage":{"primary":{"percent":10},"plan":"Ultra"}}"#.utf8)
        let fromJSON = try JSONDecoder().decode(QuotaAccount.self, from: json)
        XCTAssertEqual(fromJSON.plan, "Ultra")
        XCTAssertEqual(fromJSON.usage.plan, "Ultra")
    }

    func testProviderUsageDecodeToleratesMalformedPrimaryIsFiveHour() throws {
        let usage = try JSONDecoder().decode(
            ProviderUsage.self,
            from: Data(#"{"primary":{"percent":25},"plan":"Pro","primaryIsFiveHour":"true"}"#.utf8)
        )
        XCTAssertEqual(usage.primary.percent, 25)
        XCTAssertEqual(usage.plan, "Pro")
        XCTAssertNil(usage.primaryIsFiveHour)

        let account = try JSONDecoder().decode(
            QuotaAccount.self,
            from: Data(#"{"id":"work-gemini","label":"Work","usage":{"primary":{"percent":30},"primaryIsFiveHour":"true"}}"#.utf8)
        )
        XCTAssertEqual(account.usage.primary.percent, 30)
        XCTAssertNil(account.usage.primaryIsFiveHour)
    }

    func testCodexCachedRecoveryOn429AttachesVerifiedJWTPlan() throws {
        let storePath = root.appendingPathComponent("codex-429-plan.db").path
        let store = UsageStore(path: storePath)
        let token = try jwt([
            "sub": "codex-429-user",
            "https://api.openai.com/profile": ["email": "codex429@example.test"],
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "codex-429-user",
                "chatgpt_account_id": "ws-429",
                "chatgpt_plan_type": "plus",
            ],
        ])
        var status = 200
        let fetcher = UsageFetcher(
            cacheStore: store,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .success((token, "ws-429")) },
            claudeConfigProvider: { nil },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("missing").path,
            antigravityUsageProvider: { nil },
            requestHandler: { [self] _ in
                if status == 200 {
                    return outcome(#"{"user_id":"codex-429-user","account_id":"ws-429","rate_limit":{"primary_window":{"used_percent":30}}}"#)
                }
                return UsageFetcher.HTTPOutcome(data: Data("{}".utf8), status: 429, retryAfter: 60)
            }
        )

        // Seed cache on HTTP 200.
        let initial = refresh(fetcher)
        XCTAssertEqual(initial.codex.accounts?.first?.plan, "Plus")
        XCTAssertEqual(initial.codex.accounts?.first?.usage.primary.percent, 30)

        // Fresh fetcher against the same UsageStore receives 429 and recovers cached windows + verified JWT plan.
        status = 429
        let recoveringFetcher = UsageFetcher(
            cacheStore: store,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .success((token, "ws-429")) },
            claudeConfigProvider: { nil },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("missing").path,
            antigravityUsageProvider: { nil },
            requestHandler: { _ in
                UsageFetcher.HTTPOutcome(data: Data("{}".utf8), status: 429, retryAfter: 60)
            }
        )
        let recovered = refresh(recoveringFetcher)
        XCTAssertEqual(recovered.codex.accounts?.first?.usage.isCached, true)
        XCTAssertEqual(recovered.codex.accounts?.first?.usage.primary.percent, 30)
        XCTAssertEqual(recovered.codex.accounts?.first?.plan, "Plus")
        XCTAssertEqual(recovered.codex.plan, "Plus")
    }

    func testClaudePlanPreservesSpecificMaxMultiplierOverGenericMax() throws {
        XCTAssertEqual(UsageFetcher.preferredClaudePlan("Max", fallback: "Max 20x"), "Max 20x")
        XCTAssertEqual(UsageFetcher.preferredClaudePlan("Max", fallback: "Max 5x"), "Max 5x")
        XCTAssertEqual(UsageFetcher.preferredClaudePlan("Pro", fallback: "Max 20x"), "Pro")
        XCTAssertEqual(UsageFetcher.preferredClaudePlan("Max 5x", fallback: "Max 20x"), "Max 5x")
        XCTAssertEqual(UsageFetcher.preferredClaudePlan(nil, fallback: "Max 20x"), "Max 20x")
        XCTAssertEqual(UsageFetcher.preferredClaudePlan("Max", fallback: nil), "Max")

        let keychainData = Data(#"{"claudeAiOauth":{"accessToken":"tok","accountUuid":"u1","organizationUuid":"o1","subscriptionType":"max","rateLimitTier":"default_claude_max_20x"}}"#.utf8)
        let cred = try XCTUnwrap(UsageFetcher.claudeCredential(keychainData))
        XCTAssertEqual(cred.plan, "Max 20x")

        let configData = Data(#"{"oauthAccount":{"accountUuid":"u1","organizationUuid":"o1","emailAddress":"max@example.test","organizationType":"claude_max"}}"#.utf8)
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .success(cred) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { configData },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("missing").path,
            antigravityUsageProvider: { nil },
            requestHandler: { [self] _ in
                outcome(#"{"five_hour":{"utilization":15},"account":{"uuid":"u1"},"organization":{"uuid":"o1"}}"#)
            }
        )
        let snapshot = refresh(fetcher)
        XCTAssertEqual(snapshot.claude.accounts?.first?.plan, "Max 20x")
        XCTAssertEqual(snapshot.claude.plan, "Max 20x")
    }

    func testAntigravityOneSidedUnknownRecoversOnImmediateRetry() throws {
        let usageJSON = Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.40}]}]}}}"#.utf8)
        let okLogin = Data("Signed in as stable@example.test (Google OAuth).".utf8)
        let expectedID = ClusterCrypto.protectedQuotaID(
            try XCTUnwrap(QuotaIdentity.antigravity(email: "stable@example.test"))
        )

        // Case 1: before returns .unknown (nil), immediate retry BEFORE readUsage succeeds, after succeeds.
        var beforeResponses: [Data?] = [nil, okLogin, okLogin]
        var beforeTrace: [String] = []
        let fetcherBefore = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-before").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-before").path,
            antigravityUsageProvider: {
                beforeTrace.append("usage")
                return usageJSON
            },
            antigravityLoginProvider: {
                let next = beforeResponses.isEmpty ? nil : beforeResponses.removeFirst()
                beforeTrace.append(next == nil ? "login:nil" : "login:ok")
                return next
            }
        )
        let snapBefore = refresh(fetcherBefore).gemini
        XCTAssertEqual(snapBefore.accounts?.count, 1)
        XCTAssertEqual(snapBefore.accounts?.first?.id, expectedID)
        XCTAssertEqual(snapBefore.accounts?.first?.email, "stable@example.test")
        XCTAssertNil(snapBefore.accounts?.first?.unidentified)
        XCTAssertEqual(snapBefore.weekly.percent, 60)
        XCTAssertEqual(beforeTrace, ["login:nil", "login:ok", "usage", "login:ok"])

        // Case 2: before succeeds, after returns .unknown (nil), immediate retry AFTER readUsage succeeds.
        var afterResponses: [Data?] = [okLogin, nil, okLogin]
        var afterTrace: [String] = []
        let fetcherAfter = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-after").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-after").path,
            antigravityUsageProvider: {
                afterTrace.append("usage")
                return usageJSON
            },
            antigravityLoginProvider: {
                let next = afterResponses.isEmpty ? nil : afterResponses.removeFirst()
                afterTrace.append(next == nil ? "login:nil" : "login:ok")
                return next
            }
        )
        let snapAfter = refresh(fetcherAfter).gemini
        XCTAssertEqual(snapAfter.accounts?.count, 1)
        XCTAssertEqual(snapAfter.accounts?.first?.id, expectedID)
        XCTAssertEqual(snapAfter.accounts?.first?.email, "stable@example.test")
        XCTAssertNil(snapAfter.accounts?.first?.unidentified)
        XCTAssertEqual(snapAfter.weekly.percent, 60)
        XCTAssertEqual(afterTrace, ["login:ok", "usage", "login:nil", "login:ok"])
    }

    func testAntigravityOneSidedUnknownWhenRetryFailsRespectsPriorVerification() throws {
        let usageJSON = Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.35}]}]}}}"#.utf8)
        let okA = Data("Signed in as verified@example.test (Google OAuth).".utf8)
        let okB = Data("Signed in as other@example.test (Google OAuth).".utf8)

        // 1. Cold start (never verified): one-sided unknown + retry failure stays anonymous.
        var coldResponses: [Data?] = [okA, nil, nil]
        let coldFetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-cold").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-cold").path,
            antigravityUsageProvider: { usageJSON },
            antigravityLoginProvider: { coldResponses.isEmpty ? nil : coldResponses.removeFirst() }
        )
        let coldSnap = refresh(coldFetcher).gemini
        XCTAssertNil(coldSnap.accounts)
        XCTAssertEqual(coldSnap.weekly.percent, 65)
        XCTAssertEqual(coldFetcher.localAccounts.antigravity, "verified@example.test")

        // 2. Previously verified account: one-sided unknown + retry failure retains attribution.
        var warmResponses: [Data?] = [okA, okA]
        let warmFetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-warm").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-warm").path,
            antigravityUsageProvider: { usageJSON },
            antigravityLoginProvider: { warmResponses.isEmpty ? nil : warmResponses.removeFirst() }
        )
        let initial = try XCTUnwrap(refresh(warmFetcher).gemini.accounts?.first)
        XCTAssertEqual(initial.email, "verified@example.test")

        warmResponses = [okA, nil, nil]
        let retained = refresh(warmFetcher).gemini
        XCTAssertEqual(retained.accounts?.count, 1)
        XCTAssertEqual(retained.accounts?.first?.id, initial.id)
        XCTAssertEqual(retained.accounts?.first?.email, "verified@example.test")
        XCTAssertFalse(retained.usageCached)

        // 3. Different email after double pre-usage .unknown must NOT misattribute to B.
        warmResponses = [nil, nil, okB]
        let different = refresh(warmFetcher).gemini
        XCTAssertNil(different.accounts)
        XCTAssertEqual(warmFetcher.localAccounts.antigravity, "other@example.test")
    }

    func testAntigravityBothUnknownPreservesVerifiedSnapshotAsCachedAndQuickRetryRecovers() throws {
        let stateLock = NSLock()
        var remaining = 0.75
        var loginResponse: Data? = Data("Signed in as agy@example.test (Google OAuth).".utf8)
        var loginCalls = 0
        var claudeCalls = 0
        var codexCalls = 0
        var geminiCLICalls = 0
        let allowQuickRetry = DispatchSemaphore(value: 0)

        let fetcher = UsageFetcher(
            claudeCredentialProvider: {
                stateLock.holding { claudeCalls += 1 }
                return .failure(.invalidClaudeCredentials)
            },
            codexCredentialsProvider: {
                stateLock.holding { codexCalls += 1 }
                return .failure(.missingCodexFile)
            },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-retry").path,
            geminiCredentialsProvider: {
                stateLock.holding { geminiCLICalls += 1 }
                return nil
            },
            antigravityStatuslinePath: root.appendingPathComponent("none-retry").path,
            antigravityUsageProvider: {
                let value = stateLock.holding { remaining }
                return Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":\#(value)}]}]}}}"#.utf8)
            },
            antigravityLoginProvider: {
                let callIndex = stateLock.holding { () -> Int in
                    loginCalls += 1
                    return loginCalls
                }
                // Poll 1 uses calls 1-2; Poll 2 (outage) uses calls 3-5; call 6 is the quick retry.
                if callIndex == 6 {
                    _ = allowQuickRetry.wait(timeout: .now() + 5)
                }
                return stateLock.holding { loginResponse }
            },
            antigravityRetryDelay: 0.01
        )

        // Poll 1: verified live snapshot (25% used).
        let first = refresh(fetcher).gemini
        let firstAccount = try XCTUnwrap(first.accounts?.first)
        XCTAssertEqual(first.accounts?.count, 1)
        XCTAssertEqual(firstAccount.email, "agy@example.test")
        XCTAssertEqual(firstAccount.usage.weekly.percent, 25)
        XCTAssertFalse(firstAccount.usage.isCached)

        // Poll 2: both before and after login return .unknown (nil).
        // Must preserve previously verified snapshot marked isCached = true (no anonymous row),
        // and schedule targeted quick retry.
        stateLock.holding {
            loginResponse = nil
            remaining = 0.50
        }
        let retryRecovered = expectation(description: "quick retry recovers live antigravity usage")
        var recoveredOnce = false
        fetcher.onUpdate = { [weak fetcher] in
            guard let fetcher, !recoveredOnce else { return }
            let current = StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot()).gemini
            if let account = current.accounts?.first,
               !account.usage.isCached,
               account.usage.weekly.percent == 50 {
                recoveredOnce = true
                retryRecovered.fulfill()
            }
        }

        let duringOutage = refresh(fetcher).gemini
        XCTAssertEqual(duringOutage.accounts?.count, 1)
        XCTAssertEqual(duringOutage.accounts?.first?.id, firstAccount.id)
        XCTAssertEqual(duringOutage.accounts?.first?.email, "agy@example.test")
        XCTAssertNil(duringOutage.accounts?.first?.unidentified)
        XCTAssertEqual(duringOutage.accounts?.first?.usage.weekly.percent, 25)
        XCTAssertTrue(duringOutage.accounts?.first?.usage.isCached == true)

        let countsBeforeRetry = stateLock.holding { (claudeCalls, codexCalls, geminiCLICalls) }
        // Restore login and release quick retry deterministically.
        stateLock.holding {
            loginResponse = Data("Signed in as agy@example.test (Google OAuth).".utf8)
        }
        allowQuickRetry.signal()
        wait(for: [retryRecovered], timeout: 3)

        let afterRetry = StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot()).gemini
        XCTAssertEqual(afterRetry.accounts?.count, 1)
        XCTAssertEqual(afterRetry.accounts?.first?.id, firstAccount.id)
        XCTAssertEqual(afterRetry.accounts?.first?.usage.weekly.percent, 50)
        XCTAssertFalse(afterRetry.accounts?.first?.usage.isCached == true)

        // Targeted quick retry must NOT touch Claude, Codex, or Gemini CLI providers.
        let countsAfterRetry = stateLock.holding { (claudeCalls, codexCalls, geminiCLICalls) }
        XCTAssertEqual(countsAfterRetry.0, countsBeforeRetry.0)
        XCTAssertEqual(countsAfterRetry.1, countsBeforeRetry.1)
        XCTAssertEqual(countsAfterRetry.2, countsBeforeRetry.2)

        // Expired prior snapshot must NOT be preserved as an empty cached shell on double-.unknown.
        var now = Date()
        let expiryFormatter = ISO8601DateFormatter()
        var resetTime = expiryFormatter.string(from: now.addingTimeInterval(600))
        var expiryLogin: Data? = Data("Signed in as agy@example.test (Google OAuth).".utf8)
        var expiryRemaining = 0.75
        let expiryFetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-exp").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-exp").path,
            antigravityUsageProvider: {
                Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":\#(expiryRemaining),"reset_time":"\#(resetTime)"}]}]}}}"#.utf8)
            },
            antigravityLoginProvider: { expiryLogin },
            antigravityRetryDelay: 60,
            pollTime: { now }
        )
        let seeded = refresh(expiryFetcher).gemini
        XCTAssertEqual(seeded.accounts?.count, 1)
        XCTAssertEqual(seeded.weekly.percent, 25)

        // Advance past the prior window's reset_time, fail login on both sides, return fresh live usage.
        now = now.addingTimeInterval(900)
        resetTime = expiryFormatter.string(from: now.addingTimeInterval(3600))
        expiryRemaining = 0.50
        expiryLogin = nil
        let afterExpiry = refresh(expiryFetcher).gemini
        XCTAssertNil(afterExpiry.accounts, "Expired prior snapshot must not be preserved as an empty shell")
        XCTAssertEqual(afterExpiry.weekly.percent, 50)
        XCTAssertFalse(afterExpiry.usageCached)
    }

    func testAntigravityAccountSwitchDuringQueryRemainsUnattributed() throws {
        let usageJSON = Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.25}]}]}}}"#.utf8)
        let loginA = Data("Signed in as alice@example.test (Google OAuth).".utf8)
        let loginB = Data("Signed in as bob@example.test (Google OAuth).".utf8)

        // 1. Direct A -> B switch across before/after.
        var responses: [Data?] = [loginA, loginB]
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-switch").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-switch").path,
            antigravityUsageProvider: { usageJSON },
            antigravityLoginProvider: { responses.isEmpty ? nil : responses.removeFirst() }
        )
        let switched = refresh(fetcher).gemini
        XCTAssertNil(switched.accounts)
        XCTAssertEqual(switched.weekly.percent, 75)
        XCTAssertEqual(fetcher.localAccounts.antigravity, "bob@example.test")

        // 2. Switch detected on immediate post-usage retry (before=A, after=nil, retry=B).
        responses = [loginA, nil, loginB]
        let retrySwitched = refresh(fetcher).gemini
        XCTAssertNil(retrySwitched.accounts)
        XCTAssertEqual(retrySwitched.weekly.percent, 75)
        XCTAssertEqual(fetcher.localAccounts.antigravity, "bob@example.test")

        // 3. Before fails twice (.unknown), readUsage runs for A, after sees B:
        //    neither an unverified fetcher nor an A-verified fetcher may misattribute to B.
        responses = [nil, nil, loginB]
        let coldDoubleUnknownBefore = refresh(fetcher).gemini
        XCTAssertNil(coldDoubleUnknownBefore.accounts)
        XCTAssertEqual(coldDoubleUnknownBefore.weekly.percent, 75)
        XCTAssertEqual(fetcher.localAccounts.antigravity, "bob@example.test")

        responses = [loginA, loginA]
        let verifiedA = try XCTUnwrap(refresh(fetcher).gemini.accounts?.first)
        XCTAssertEqual(verifiedA.email, "alice@example.test")

        responses = [nil, nil, loginB]
        let verifiedADoubleUnknownBefore = refresh(fetcher).gemini
        XCTAssertNil(verifiedADoubleUnknownBefore.accounts)
        XCTAssertEqual(verifiedADoubleUnknownBefore.weekly.percent, 75)
        XCTAssertEqual(fetcher.localAccounts.antigravity, "bob@example.test")
    }

    func testAntigravityPersistentPlanSurvivesStaleOrDeletedStatuslineAndRestart() throws {
        var now = Date(timeIntervalSince1970: 1_790_000_000)
        let dbPath = root.appendingPathComponent("agy-plan.db").path
        let statuslineFile = try write("agy-statusline.json", [
            "email": "pro-user@example.test",
            "plan_tier": "Google AI Pro",
            "quota": ["gemini-weekly": ["remaining_fraction": 0.40]],
        ])
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-300)],
            ofItemAtPath: statuslineFile.path
        )
        let usageWithoutPlan = Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.30}]}]}}}"#.utf8)
        var currentEmail = "pro-user@example.test"

        func makeFetcher(store: UsageStore?) -> UsageFetcher {
            UsageFetcher(
                cacheStore: store,
                claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
                codexCredentialsProvider: { .failure(.missingCodexFile) },
                claudeConfigProvider: { nil },
                claudeStatuslinePath: root.appendingPathComponent("missing-plan").path,
                geminiCredentialsProvider: { nil },
                antigravityStatuslinePath: statuslineFile.path,
                antigravityUsageProvider: { usageWithoutPlan },
                antigravityLoginProvider: {
                    Data("Signed in as \(currentEmail) (Google OAuth).".utf8)
                },
                pollTime: { now }
            )
        }

        // 1. First run reads plan from statusline file and persists it in UsageStore.
        let store1 = UsageStore(path: dbPath)
        let fetcher1 = makeFetcher(store: store1)
        let initial = refresh(fetcher1).gemini
        XCTAssertEqual(initial.accounts?.first?.plan, "Pro")
        XCTAssertEqual(initial.plan, "Pro")

        // 2. Age statusline past 24h AND restart with a brand-new UsageFetcher + UsageStore.
        now = now.addingTimeInterval(25 * 3600)
        let store2 = UsageStore(path: dbPath)
        let fetcher2 = makeFetcher(store: store2)
        let afterStaleRestart = refresh(fetcher2).gemini
        XCTAssertEqual(afterStaleRestart.accounts?.first?.plan, "Pro")
        XCTAssertEqual(afterStaleRestart.plan, "Pro")

        // 3. Delete statusline file completely and restart again -> still resolves "Pro".
        try FileManager.default.removeItem(at: statuslineFile)
        now = now.addingTimeInterval(3600)
        let store3 = UsageStore(path: dbPath)
        let fetcher3 = makeFetcher(store: store3)
        let afterDeleteRestart = refresh(fetcher3).gemini
        XCTAssertEqual(afterDeleteRestart.accounts?.first?.plan, "Pro")
        XCTAssertEqual(afterDeleteRestart.plan, "Pro")

        // 4. Switching to a different email must NOT inherit "Pro".
        currentEmail = "other-user@example.test"
        let switched = refresh(fetcher3).gemini
        XCTAssertNil(switched.accounts?.first?.plan)
        XCTAssertNil(switched.plan)

        // 5. After 30 days maxAge, persisted plan expires.
        currentEmail = "pro-user@example.test"
        now = now.addingTimeInterval(UsageStore.accountPlanMaxAge + 3600)
        let expired = refresh(makeFetcher(store: UsageStore(path: dbPath))).gemini
        XCTAssertNil(expired.accounts?.first?.plan)
        XCTAssertNil(expired.plan)

        // 6. Verify SQLite file contains neither plaintext email nor raw ownerID.
        let rawDB = try Data(contentsOf: URL(fileURLWithPath: dbPath))
        let ownerID = try XCTUnwrap(QuotaIdentity.antigravity(email: "pro-user@example.test"))
        XCTAssertNil(rawDB.range(of: Data("pro-user@example.test".utf8)))
        XCTAssertNil(rawDB.range(of: Data(ownerID.utf8)))

        // 7. In-memory fallback (cacheStore == nil) preserves plan across statusline -> live transition for same owner.
        let memStatusline = try write("agy-mem.json", [
            "email": "mem@example.test",
            "plan_tier": "Google AI Ultra",
            "quota": ["gemini-weekly": ["remaining_fraction": 0.40]],
        ])
        let memNow = Date()
        try FileManager.default.setAttributes(
            [.modificationDate: memNow.addingTimeInterval(-60)],
            ofItemAtPath: memStatusline.path
        )
        var returnLiveUsage = false
        let memFetcher = UsageFetcher(
            cacheStore: nil,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-mem").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: memStatusline.path,
            antigravityUsageProvider: { returnLiveUsage ? usageWithoutPlan : nil },
            antigravityLoginProvider: { Data("Signed in as mem@example.test (Google OAuth).".utf8) }
        )
        let fromStatusline = refresh(memFetcher).gemini
        XCTAssertEqual(fromStatusline.accounts?.first?.plan, "Ultra")
        try FileManager.default.removeItem(at: memStatusline)
        returnLiveUsage = true
        let fromLive = refresh(memFetcher).gemini
        XCTAssertEqual(fromLive.accounts?.first?.plan, "Ultra")
    }

    func testClusterMergeKeepsTwoDistinctAccountsWithEqualQuotasSeparate() throws {
        let now = Date()
        let resetAt = now.addingTimeInterval(4 * 3600)
        let ownerA = try XCTUnwrap(QuotaIdentity.antigravity(email: "first@example.test"))
        let ownerB = try XCTUnwrap(QuotaIdentity.antigravity(email: "second@example.test"))
        let idA = ClusterCrypto.protectedQuotaID(ownerA)
        let idB = ClusterCrypto.protectedQuotaID(ownerB)
        XCTAssertNotEqual(idA, idB)

        let equalUsage = ProviderUsage(
            primary: UsageWindow(percent: 42, resetMinutes: 240, resetAt: resetAt),
            weekly: UsageWindow(percent: 68, resetMinutes: 4000, resetAt: now.addingTimeInterval(240_000)),
            plan: "Pro",
            fetchedAt: now
        )
        let rowA = QuotaAccount(
            id: idA,
            label: QuotaIdentity.automaticLabel(idA, product: "Antigravity"),
            usage: equalUsage,
            sourceNode: "Mac-A",
            email: "first@example.test",
            plan: "Pro"
        )
        let rowB = QuotaAccount(
            id: idB,
            label: QuotaIdentity.automaticLabel(idB, product: "Antigravity"),
            usage: equalUsage,
            sourceNode: "Mac-B",
            email: "second@example.test",
            plan: "Pro"
        )

        let merged = try XCTUnwrap(ClusterManager.mergeAccounts([
            (now, AgentStatus(accounts: [rowA])),
            (now, AgentStatus(accounts: [rowB])),
        ], now: now))
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(Set(merged.map(\.id)), Set([idA, idB]))
        XCTAssertEqual(Set(merged.compactMap(\.email)), Set(["first@example.test", "second@example.test"]))
    }

    func testAntigravityDoubleUnknownWithNilUsagePreservesVerifiedSnapshotAndQuickRetryRecovers() throws {
        let stateLock = NSLock()
        var loginResponse: Data? = Data("Signed in as nil-usage@example.test (Google OAuth).".utf8)
        var usageResponse: Data? = Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.75}]}]}}}"#.utf8)
        var loginCalls = 0
        let allowQuickRetry = DispatchSemaphore(value: 0)

        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-nil-usage").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-nil-usage").path,
            antigravityUsageProvider: { stateLock.holding { usageResponse } },
            antigravityLoginProvider: {
                let callIndex = stateLock.holding { () -> Int in
                    loginCalls += 1
                    return loginCalls
                }
                // Poll 1 uses calls 1-2; Poll 2 (outage) uses calls 3-5; call 6 is the quick retry.
                if callIndex == 6 {
                    _ = allowQuickRetry.wait(timeout: .now() + 5)
                }
                return stateLock.holding { loginResponse }
            },
            antigravityRetryDelay: 0.01
        )

        // Poll 1: verified live snapshot (25% used).
        let first = refresh(fetcher).gemini
        let firstAccount = try XCTUnwrap(first.accounts?.first)
        XCTAssertEqual(firstAccount.usage.weekly.percent, 25)
        XCTAssertFalse(firstAccount.usage.isCached)

        // Poll 2: BOTH login AND usage fail (nil). Must preserve verified snapshot as cached and trigger quick retry.
        stateLock.holding {
            loginResponse = nil
            usageResponse = nil
        }
        let recovered = expectation(description: "quick retry recovers after both login and usage failed")
        var didFulfill = false
        fetcher.onUpdate = { [weak fetcher] in
            guard let fetcher, !didFulfill else { return }
            let current = StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot()).gemini
            if let account = current.accounts?.first,
               !account.usage.isCached,
               account.usage.weekly.percent == 50 {
                didFulfill = true
                recovered.fulfill()
            }
        }

        let duringOutage = refresh(fetcher).gemini
        XCTAssertEqual(duringOutage.accounts?.count, 1)
        XCTAssertEqual(duringOutage.accounts?.first?.id, firstAccount.id)
        XCTAssertEqual(duringOutage.accounts?.first?.usage.weekly.percent, 25)
        XCTAssertTrue(duringOutage.accounts?.first?.usage.isCached == true)

        // Restore login + usage and release quick retry deterministically.
        stateLock.holding {
            loginResponse = Data("Signed in as nil-usage@example.test (Google OAuth).".utf8)
            usageResponse = Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.50}]}]}}}"#.utf8)
        }
        allowQuickRetry.signal()
        wait(for: [recovered], timeout: 3)

        let afterRetry = StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot()).gemini
        XCTAssertEqual(afterRetry.accounts?.count, 1)
        XCTAssertEqual(afterRetry.accounts?.first?.id, firstAccount.id)
        XCTAssertEqual(afterRetry.accounts?.first?.usage.weekly.percent, 50)
        XCTAssertFalse(afterRetry.accounts?.first?.usage.isCached == true)
    }

    func testStaleQuickRetryInvalidatedBySignedOutForcedRefreshDoesNotOverwriteLoginState() throws {
        let stateLock = NSLock()
        let okA = Data("Signed in as race@example.test (Google OAuth).".utf8)
        let signedOut = Data("Not signed in.".utf8)
        let usageJSON = Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.75}]}]}}}"#.utf8)

        enum Phase {
            case initial
            case outage
            case quickRetryBlocked
            case signedOutRefresh
            case postLogoutOneSided
        }
        var phase: Phase = .initial
        var oneSidedResponses: [Data?] = [okA, nil, nil]
        var quickRetryThread: pthread_t?
        let retryEnteredUsage = DispatchSemaphore(value: 0)
        let releaseRetryUsage = DispatchSemaphore(value: 0)
        let retryAfterLoginReturned = DispatchSemaphore(value: 0)

        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-race").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-race").path,
            antigravityUsageProvider: {
                let current = stateLock.holding { phase }
                if current == .quickRetryBlocked {
                    stateLock.holding { quickRetryThread = pthread_self() }
                    retryEnteredUsage.signal()
                    _ = releaseRetryUsage.wait(timeout: .now() + 5)
                    return usageJSON
                }
                return usageJSON
            },
            antigravityLoginProvider: {
                let isQuickRetryThread = stateLock.holding { () -> Bool in
                    guard let retryThread = quickRetryThread,
                          pthread_equal(pthread_self(), retryThread) != 0 else {
                        return false
                    }
                    quickRetryThread = nil
                    return true
                }
                if isQuickRetryThread {
                    // Stale quick retry gets its OWN .signedIn(A) response on afterState,
                    // independent of the concurrent .signedOut forced refresh.
                    defer { retryAfterLoginReturned.signal() }
                    return okA
                }
                let current = stateLock.holding { phase }
                switch current {
                case .initial:
                    return okA
                case .outage:
                    return nil
                case .quickRetryBlocked:
                    return okA
                case .signedOutRefresh:
                    return signedOut
                case .postLogoutOneSided:
                    return stateLock.holding {
                        oneSidedResponses.isEmpty ? nil : oneSidedResponses.removeFirst()
                    }
                }
            },
            antigravityRetryDelay: 0.01
        )

        // 1. Verify initial account.
        let initial = refresh(fetcher).gemini
        XCTAssertEqual(initial.accounts?.first?.email, "race@example.test")

        // 2. Trigger double-.unknown outage to schedule quick retry.
        stateLock.holding { phase = .outage }
        let outage = refresh(fetcher).gemini
        XCTAssertEqual(outage.accounts?.first?.email, "race@example.test")
        XCTAssertTrue(outage.accounts?.first?.usage.isCached == true)

        // 3. Let quick retry start and block inside readUsage (having already read okA as beforeState).
        stateLock.holding { phase = .quickRetryBlocked }
        XCTAssertEqual(retryEnteredUsage.wait(timeout: .now() + 3), .success)

        // 4. While quick retry is in-flight, run a forced refresh that observes explicit .signedOut.
        stateLock.holding { phase = .signedOutRefresh }
        let loggedOut = refresh(fetcher, force: true).gemini
        XCTAssertNil(loggedOut.accounts)
        XCTAssertNil(fetcher.localAccounts.antigravity)

        // 5. Release the stale quick retry; its after-login returns okA independently and signals completion.
        releaseRetryUsage.signal()
        XCTAssertEqual(retryAfterLoginReturned.wait(timeout: .now() + 3), .success)
        // Drain any remaining lock check on the utility worker after after-login returned.
        Thread.sleep(forTimeInterval: 0.02)

        // 6. Stale quick retry must NOT have overwritten observedAntigravityLoginEmail or lastVerifiedAntigravityEmail.
        XCTAssertTrue(fetcher.localEmailHints { ClusterCrypto.protectedQuotaID($0) }.isEmpty)
        XCTAssertNil(StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot()).gemini.accounts)

        // A subsequent one-sided unknown check for race@example.test must stay anonymous (not reuse cleared verification).
        stateLock.holding { phase = .postLogoutOneSided }
        let afterSignOut = refresh(fetcher).gemini
        XCTAssertNil(afterSignOut.accounts, "Cleared verification state must not be resurrected by stale quick retry")
        XCTAssertEqual(fetcher.localAccounts.antigravity, "race@example.test")
    }

    func testPreservedSnapshotOnDay29DoesNotRenewPlanTTLInUsageStore() throws {
        var now = Date()
        let dbPath = root.appendingPathComponent("agy-plan-no-renew.db").path
        let statuslineFile = try write("agy-no-renew.json", [
            "email": "ttl@example.test",
            "plan_tier": "Google AI Pro",
            "quota": ["gemini-weekly": ["remaining_fraction": 0.40]],
        ])
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-60)],
            ofItemAtPath: statuslineFile.path
        )
        let usageWithoutPlan = Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.25}]}]}}}"#.utf8)
        var loginData: Data? = Data("Signed in as ttl@example.test (Google OAuth).".utf8)

        let store = UsageStore(path: dbPath)
        let fetcher = UsageFetcher(
            cacheStore: store,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-ttl").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: statuslineFile.path,
            antigravityUsageProvider: { usageWithoutPlan },
            antigravityLoginProvider: { loginData },
            antigravityRetryDelay: 60,
            pollTime: { now }
        )

        // Day 0: learn "Pro" from statusline file and persist to UsageStore.
        XCTAssertEqual(refresh(fetcher).gemini.accounts?.first?.plan, "Pro")
        try FileManager.default.removeItem(at: statuslineFile)

        // Day 29: live poll inherits "Pro" from UsageStore; then double-.unknown preserves that snapshot.
        now = now.addingTimeInterval(29 * 24 * 3600)
        XCTAssertEqual(refresh(fetcher).gemini.accounts?.first?.plan, "Pro")

        loginData = nil
        let preserved = refresh(fetcher).gemini
        XCTAssertEqual(preserved.accounts?.first?.plan, "Pro")
        XCTAssertTrue(preserved.accounts?.first?.usage.isCached == true)

        // Day 31 (total 31 days since Day 0): plan MUST expire both without restart AND after restart!
        now = now.addingTimeInterval(2 * 24 * 3600)
        loginData = Data("Signed in as ttl@example.test (Google OAuth).".utf8)
        let sameProcessDay31 = refresh(fetcher).gemini
        XCTAssertNil(sameProcessDay31.accounts?.first?.plan)
        XCTAssertNil(sameProcessDay31.plan)

        let restarted = UsageFetcher(
            cacheStore: UsageStore(path: dbPath),
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-ttl-2").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: statuslineFile.path,
            antigravityUsageProvider: { usageWithoutPlan },
            antigravityLoginProvider: { loginData },
            antigravityRetryDelay: 60,
            pollTime: { now }
        )
        let restartedDay31 = refresh(restarted).gemini
        XCTAssertNil(restartedDay31.accounts?.first?.plan)
        XCTAssertNil(restartedDay31.plan)
    }

    func testInMemoryAntigravityPlanExpiresAfter30DaysWithoutRestart() throws {
        var now = Date()
        var includePlan = true
        let fetcher = UsageFetcher(
            cacheStore: nil,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-inmem-ttl").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-inmem-ttl").path,
            antigravityUsageProvider: {
                let planField = includePlan ? #""plan_tier":"Google AI Ultra","# : ""
                return Data("""
                {\(planField)"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.25}]}]}}}
                """.utf8)
            },
            antigravityLoginProvider: { Data("Signed in as uptime@example.test (Google OAuth).".utf8) },
            pollTime: { now }
        )

        // Day 0: live CLI carries plan_tier -> "Ultra".
        XCTAssertEqual(refresh(fetcher).gemini.accounts?.first?.plan, "Ultra")

        // Day 29: live CLI omits plan_tier -> in-memory plan still valid.
        includePlan = false
        now = now.addingTimeInterval(29 * 24 * 3600)
        XCTAssertEqual(refresh(fetcher).gemini.accounts?.first?.plan, "Ultra")

        // Day 31: >30 days continuous uptime -> in-memory plan expires to nil without restart.
        now = now.addingTimeInterval(2 * 24 * 3600)
        let expired = refresh(fetcher).gemini
        XCTAssertNil(expired.accounts?.first?.plan)
        XCTAssertNil(expired.plan)
    }

    func testDoubleUnknownDropsNoResetSnapshotOlderThanSixHours() throws {
        var now = Date()
        var loginData: Data? = Data("Signed in as sixhour@example.test (Google OAuth).".utf8)
        var remaining = 0.75
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-6h").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-6h").path,
            antigravityUsageProvider: {
                Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":\#(remaining)}]}]}}}"#.utf8)
            },
            antigravityLoginProvider: { loginData },
            antigravityRetryDelay: 60,
            pollTime: { now }
        )

        // Poll 1: verified snapshot with NO reset_time (25% used).
        let seeded = refresh(fetcher).gemini
        XCTAssertEqual(seeded.accounts?.count, 1)
        XCTAssertEqual(seeded.weekly.percent, 25)

        // Advance > 6 hours, fail login on both sides, return fresh anonymous CLI usage (50% used).
        now = now.addingTimeInterval(6 * 3600 + 60)
        loginData = nil
        remaining = 0.50
        let fallback = refresh(fetcher).gemini
        XCTAssertNil(fallback.accounts, "Verified snapshot older than 6h without resetAt must not be preserved")
        XCTAssertEqual(fallback.weekly.percent, 50)
        XCTAssertFalse(fallback.usageCached)
    }

    func testAcceptingDifferentEmbeddedAccountWhileUnknownRevokesPriorVerification() throws {
        let dbPath = root.appendingPathComponent("revoke-verify.db").path
        let store = UsageStore(path: dbPath)
        let okA = Data("Signed in as a@example.test (Google OAuth).".utf8)
        var loginResponses: [Data?] = [okA, okA]
        var usageJSON = Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.75}]}]}}}"#.utf8)

        let fetcher = UsageFetcher(
            cacheStore: store,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-revoke").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-revoke").path,
            antigravityUsageProvider: { usageJSON },
            antigravityLoginProvider: { loginResponses.isEmpty ? nil : loginResponses.removeFirst() },
            antigravityRetryDelay: 60
        )

        // 1. Verify account A.
        let initial = refresh(fetcher).gemini
        XCTAssertEqual(initial.accounts?.first?.email, "a@example.test")

        // 2. Double-.unknown login, but usage carries embedded email B -> accepted as B and revokes A's verification.
        loginResponses = [nil, nil, nil]
        usageJSON = Data(#"{"email":"b@example.test","command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.50}]}]}}}"#.utf8)
        let switchedToB = refresh(fetcher).gemini
        XCTAssertEqual(switchedToB.accounts?.first?.email, "b@example.test")

        // 3. Subsequent poll: before=.unknown (twice), anonymous usage with plan_tier, after=.signedIn(A).
        // Because A's verification was revoked, must NOT attribute to A or persist plan to A.
        loginResponses = [nil, nil, okA]
        usageJSON = Data(#"{"plan_tier":"Google AI Ultra","command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.25}]}]}}}"#.utf8)
        let unattributed = refresh(fetcher).gemini
        XCTAssertNil(unattributed.accounts)
        XCTAssertEqual(fetcher.localAccounts.antigravity, "a@example.test")
        let ownerA = try XCTUnwrap(QuotaIdentity.antigravity(email: "a@example.test"))
        XCTAssertNil(store.cachedAccountPlan(ownerID: ownerA))
    }

    func testBeforeSignedOutImmediatelyClearsAntigravityStateAndSkipsUsageRead() throws {
        var loginData = Data("Signed in as active@example.test (Google OAuth).".utf8)
        var usageCalls = 0
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-signout").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-signout").path,
            antigravityUsageProvider: {
                usageCalls += 1
                return Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.75}]}]}}}"#.utf8)
            },
            antigravityLoginProvider: { loginData }
        )

        // Poll 1: signed in -> populates gemini & localEmailHints.
        let signedIn = refresh(fetcher).gemini
        XCTAssertEqual(signedIn.accounts?.first?.email, "active@example.test")
        XCTAssertFalse(fetcher.localEmailHints { ClusterCrypto.protectedQuotaID($0) }.isEmpty)
        XCTAssertEqual(usageCalls, 1)

        // Poll 2: beforeState == .signedOut -> clears state immediately and never invokes readUsage().
        loginData = Data("Not signed in.".utf8)
        let signedOut = refresh(fetcher).gemini
        XCTAssertNil(signedOut.accounts)
        XCTAssertFalse(signedOut.quota.hasWindows)
        XCTAssertTrue(fetcher.localEmailHints { ClusterCrypto.protectedQuotaID($0) }.isEmpty)
        XCTAssertNil(fetcher.localAccounts.antigravity)
        XCTAssertEqual(usageCalls, 1, "readUsage must not be called when beforeState is .signedOut")
    }

    func testPreservedSnapshotDoesNotRestoreStrippedOverSixHourNoResetWindows() throws {
        let formatter = ISO8601DateFormatter()

        // Case 1: valid weekly (future resetAt) + no-resetAt scopedLimits (3p-5h).
        // After >6h on double-.unknown, 3p-5h must be dropped and stay dropped (not restored by keepLastGood).
        var now1 = Date()
        let futureReset1 = formatter.string(from: now1.addingTimeInterval(24 * 3600))
        var login1: Data? = Data("Signed in as scoped@example.test (Google OAuth).".utf8)
        let fetcher1 = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-strip1").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-strip1").path,
            antigravityUsageProvider: {
                Data("""
                {"command":{"data":{"groups":[{"buckets":[
                    {"id":"gemini-weekly","remaining_fraction":0.75,"reset_time":"\(futureReset1)"},
                    {"id":"3p-5h","remaining_fraction":0.50}
                ]}]}}}
                """.utf8)
            },
            antigravityLoginProvider: { login1 },
            antigravityRetryDelay: 60,
            pollTime: { now1 }
        )
        let seeded1 = refresh(fetcher1).gemini
        XCTAssertEqual(seeded1.accounts?.first?.usage.weekly.percent, 25)
        XCTAssertEqual(seeded1.accounts?.first?.usage.scopedLimits.map(\.id), ["3p-5h"])

        now1 = now1.addingTimeInterval(6 * 3600 + 60)
        login1 = nil
        let preserved1 = refresh(fetcher1).gemini
        XCTAssertEqual(preserved1.accounts?.count, 1)
        XCTAssertEqual(preserved1.accounts?.first?.usage.weekly.percent, 25)
        XCTAssertTrue(preserved1.accounts?.first?.usage.scopedLimits.isEmpty == true)
        XCTAssertTrue(preserved1.accounts?.first?.usage.isCached == true)

        // Case 2 (reverse): no-resetAt primary + valid scopedLimits (3p-weekly with future resetAt).
        // After >6h on double-.unknown, primary must be dropped and stay dropped while 3p-weekly remains.
        var now2 = Date()
        let futureReset2 = formatter.string(from: now2.addingTimeInterval(24 * 3600))
        var login2: Data? = Data("Signed in as scoped2@example.test (Google OAuth).".utf8)
        let fetcher2 = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-strip2").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-strip2").path,
            antigravityUsageProvider: {
                Data("""
                {"command":{"data":{"groups":[{"buckets":[
                    {"id":"gemini-5h","remaining_fraction":0.50},
                    {"id":"3p-weekly","remaining_fraction":0.75,"reset_time":"\(futureReset2)"}
                ]}]}}}
                """.utf8)
            },
            antigravityLoginProvider: { login2 },
            antigravityRetryDelay: 60,
            pollTime: { now2 }
        )
        let seeded2 = refresh(fetcher2).gemini
        XCTAssertEqual(seeded2.accounts?.first?.usage.primary.percent, 50)
        XCTAssertEqual(seeded2.accounts?.first?.usage.scopedLimits.map(\.id), ["3p-weekly"])

        now2 = now2.addingTimeInterval(6 * 3600 + 60)
        login2 = nil
        let preserved2 = refresh(fetcher2).gemini
        XCTAssertEqual(preserved2.accounts?.count, 1)
        XCTAssertNil(preserved2.accounts?.first?.usage.primary.percent)
        XCTAssertEqual(preserved2.accounts?.first?.usage.scopedLimits.map(\.id), ["3p-weekly"])
        XCTAssertTrue(preserved2.accounts?.first?.usage.isCached == true)
    }

    func testNamedCodexAccountPollerRetainsPlanOn429ForSameCredential() throws {
        let token = try jwt([
            "sub": "named-codex-user",
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "named-codex-user",
                "chatgpt_account_id": "ws-named",
                "chatgpt_plan_type": "plus",
            ],
        ])
        try write("codex-named", ["tokens": ["access_token": token, "account_id": "ws-named"]])
        let accounts = QuotaConfiguration.load(from: try write("named-codex-429.json", [
            "codex": [profile("work", "codex-named")],
        ]))
        XCTAssertFalse(accounts.invalid)

        var status = 200
        let missing = root.appendingPathComponent("missing-named-429").path
        let fetcher = UsageFetcher(
            accounts: accounts,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeRefresher: { _ in false },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: missing,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: missing,
            antigravityUsageProvider: { nil },
            antigravityLoginProvider: { nil },
            requestHandler: { [self] _ in
                if status == 200 {
                    return outcome(#"{"user_id":"named-codex-user","account_id":"ws-named","plan_type":"plus","rate_limit":{"primary_window":{"used_percent":35}}}"#)
                }
                return UsageFetcher.HTTPOutcome(data: Data("{}".utf8), status: 429, retryAfter: 60)
            }
        )

        let first = try XCTUnwrap(refresh(fetcher).codex.accounts?.first)
        XCTAssertEqual(first.usage.primary.percent, 35)
        XCTAssertEqual(first.plan, "Plus")
        XCTAssertFalse(first.usage.isCached)

        status = 429
        let limited = try XCTUnwrap(refresh(fetcher).codex.accounts?.first)
        XCTAssertEqual(limited.usage.primary.percent, 35)
        XCTAssertTrue(limited.usage.isCached)
        XCTAssertEqual(limited.plan, "Plus")
        XCTAssertEqual(limited.usage.plan, "Plus")
    }

    func testResolveAntigravityPlanPrefersNewestObservedAtOverOlderStatuslineFile() throws {
        var now = Date()
        let dbPath = root.appendingPathComponent("newest-plan.db").path
        let statuslineFile = try write("agy-older-pro.json", [
            "email": "upgrade@example.test",
            "plan_tier": "Google AI Pro",
            "quota": ["gemini-weekly": ["remaining_fraction": 0.40]],
        ])
        // Statusline file says "Pro" at T1 = now - 2h (<24h).
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-2 * 3600)],
            ofItemAtPath: statuslineFile.path
        )

        var usageJSON = Data(#"{"plan_tier":"Google AI Ultra","command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.25}]}]}}}"#.utf8)

        // 1. Live CLI reports "Ultra" at T2 = now (> T1), persisted to UsageStore.
        let fetcher1 = UsageFetcher(
            cacheStore: UsageStore(path: dbPath),
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-newest-1").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: statuslineFile.path,
            antigravityUsageProvider: { usageJSON },
            antigravityLoginProvider: { Data("Signed in as upgrade@example.test (Google OAuth).".utf8) },
            pollTime: { now }
        )
        XCTAssertEqual(refresh(fetcher1).gemini.accounts?.first?.plan, "Ultra")

        // 2. Restart with a brand-new UsageFetcher against same UsageStore; live CLI omits plan_tier
        //    while older statusline file (<24h, T1) still says "Pro". Must resolve "Ultra" (newest observedAt).
        now = now.addingTimeInterval(300)
        usageJSON = Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.20}]}]}}}"#.utf8)
        let fetcher2 = UsageFetcher(
            cacheStore: UsageStore(path: dbPath),
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-newest-2").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: statuslineFile.path,
            antigravityUsageProvider: { usageJSON },
            antigravityLoginProvider: { Data("Signed in as upgrade@example.test (Google OAuth).".utf8) },
            pollTime: { now }
        )
        let afterRestart = refresh(fetcher2).gemini
        XCTAssertEqual(afterRestart.accounts?.first?.plan, "Ultra")
        XCTAssertEqual(afterRestart.plan, "Ultra")
    }

    func testOneSidedUnverifiedLoginRejectsStaleStatuslineFileAndDoesNotPersistPlan() throws {
        let now = Date()
        let dbPath = root.appendingPathComponent("stale-statusline.db").path
        let store = UsageStore(path: dbPath)
        let futureReset = ISO8601DateFormatter().string(from: now.addingTimeInterval(5 * 24 * 3600))
        let staleFile = try write("agy-stale-2d.json", [
            "email": "stale@example.test",
            "plan_tier": "Google AI Ultra",
            "quota": ["gemini-weekly": ["remaining_fraction": 0.40, "reset_time": futureReset]],
        ])
        // 2-day-old statusline file (stale > 10 min freshness window, still has future reset_time).
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-48 * 3600)],
            ofItemAtPath: staleFile.path
        )

        var loginResponses: [Data?] = [
            Data("Signed in as stale@example.test (Google OAuth).".utf8),
            nil,
            nil,
        ]
        let fetcher = UsageFetcher(
            cacheStore: store,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-stale-1").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: staleFile.path,
            antigravityUsageProvider: { nil },
            antigravityLoginProvider: { loginResponses.isEmpty ? nil : loginResponses.removeFirst() },
            pollTime: { now }
        )

        let result = refresh(fetcher).gemini
        XCTAssertNil(result.accounts, "One-sided unverified login must reject stale >10min statusline file")
        XCTAssertFalse(result.quota.hasWindows)
        let owner = try XCTUnwrap(QuotaIdentity.antigravity(email: "stale@example.test"))
        XCTAssertNil(store.cachedAccountPlan(ownerID: owner, now: now))
    }

    func testNamedCodexAccountPollerDoesNotInheritPlanAcrossWorkspacesOnLiveResponse() throws {
        let token = try jwt([
            "sub": "named-ws-user",
            "https://api.openai.com/auth": [
                "chatgpt_user_id": "named-ws-user",
                "chatgpt_account_id": "ws-a",
                "chatgpt_plan_type": "plus",
            ],
        ])
        try write("codex-ws", ["tokens": ["access_token": token, "account_id": "ws-a"]])
        let accounts = QuotaConfiguration.load(from: try write("named-codex-ws.json", [
            "codex": [profile("work", "codex-ws")],
        ]))
        XCTAssertFalse(accounts.invalid)

        var responseMode = 0
        let missing = root.appendingPathComponent("missing-named-ws").path
        let fetcher = UsageFetcher(
            accounts: accounts,
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeRefresher: { _ in false },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: missing,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: missing,
            antigravityUsageProvider: { nil },
            antigravityLoginProvider: { nil },
            requestHandler: { [self] _ in
                switch responseMode {
                case 0:
                    return outcome(#"{"user_id":"named-ws-user","account_id":"ws-a","plan_type":"plus","rate_limit":{"primary_window":{"used_percent":25}}}"#)
                case 1:
                    return UsageFetcher.HTTPOutcome(data: Data("{}".utf8), status: 429, retryAfter: 60)
                default:
                    // Live response for ws-b omitting plan_type (codexJWTPlan rejects mismatched ws-b).
                    return outcome(#"{"user_id":"named-ws-user","account_id":"ws-b","rate_limit":{"primary_window":{"used_percent":40}}}"#)
                }
            }
        )

        // 1. Live poll for ws-a -> "Plus".
        let first = try XCTUnwrap(refresh(fetcher).codex.accounts?.first)
        XCTAssertEqual(first.plan, "Plus")
        XCTAssertEqual(first.usage.primary.percent, 25)

        // 2. 429 fallback on same credential -> retains "Plus".
        responseMode = 1
        let fallback = try XCTUnwrap(refresh(fetcher).codex.accounts?.first)
        XCTAssertTrue(fallback.usage.isCached)
        XCTAssertEqual(fallback.plan, "Plus")

        // 3. Live poll for ws-b omitting plan_type -> must NOT inherit ws-a's "Plus".
        responseMode = 2
        let switchedWorkspace = try XCTUnwrap(refresh(fetcher).codex.accounts?.first)
        XCTAssertFalse(switchedWorkspace.usage.isCached)
        XCTAssertEqual(switchedWorkspace.usage.primary.percent, 40)
        XCTAssertNil(switchedWorkspace.plan)
        XCTAssertNil(switchedWorkspace.usage.plan)
    }

    func testGeminiCLIRespectsOneHourCodeAssistPlanTTLOnLiveRefresh() throws {
        for key in ["GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT_ID"] {
            if let previous = ProcessInfo.processInfo.environment[key] {
                unsetenv(key)
                addTeardownBlock { setenv(key, previous, 1) }
            }
        }
        var now = Date()
        let futureReset = ISO8601DateFormatter().string(from: now.addingTimeInterval(4 * 3600))
        var loadSucceeds = true
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-gcli-ttl").path,
            geminiCredentialsProvider: {
                .success(.init(accessToken: "valid-token", refreshToken: nil,
                               expiresAt: now.addingTimeInterval(7200), quotaSubject: "sub-ttl",
                               email: "gcli@example.test"))
            },
            antigravityStatuslinePath: root.appendingPathComponent("none-gcli-ttl").path,
            antigravityUsageProvider: { nil },
            antigravityLoginProvider: { nil },
            pollTime: { now },
            requestHandler: { [self] request in
                if request.url?.path.hasSuffix(":loadCodeAssist") == true {
                    guard loadSucceeds else { return nil }
                    return outcome(#"{"cloudaicompanionProject":"proj-ttl","paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#)
                }
                return outcome("""
                {"buckets":[{"modelId":"gemini-2.5-pro","remainingFraction":0.6,"resetTime":"\(futureReset)","window":"5h"}]}
                """)
            }
        )

        // T0: loadCodeAssist succeeds -> plan == "Pro".
        let initial = refresh(fetcher).gemini
        XCTAssertEqual(initial.accounts?.first?.plan, "Pro")
        XCTAssertEqual(initial.plan, "Pro")

        // T0 + 3601s (> 1h geminiCodeAssistTTL): loadCodeAssist fails while retrieveUserQuota succeeds -> plan == nil.
        now = now.addingTimeInterval(3601)
        loadSucceeds = false
        let afterTTL = refresh(fetcher).gemini
        XCTAssertEqual(afterTTL.accounts?.first?.usage.primary.percent, 40)
        XCTAssertNil(afterTTL.accounts?.first?.plan)
        XCTAssertNil(afterTTL.plan)
    }

    func testAfterSignedOutImmediatelyClearsAntigravityStateWhileGeminiAPIIsBlocked() throws {
        let stateLock = NSLock()
        let okA = Data("Signed in as midlogout@example.test (Google OAuth).".utf8)
        let signedOut = Data("Not signed in.".utf8)
        var loginResponses: [Data?] = [okA, okA]
        var blockGeminiAPI = false
        let enteredGeminiAPI = DispatchSemaphore(value: 0)
        let releaseGeminiAPI = DispatchSemaphore(value: 0)

        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-midlogout").path,
            geminiCredentialsProvider: {
                .success(.init(accessToken: "tok", refreshToken: nil, expiresAt: nil, quotaSubject: "sub-mid"))
            },
            antigravityStatuslinePath: root.appendingPathComponent("none-midlogout").path,
            antigravityUsageProvider: {
                Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.75}]}]}}}"#.utf8)
            },
            antigravityLoginProvider: {
                stateLock.holding { loginResponses.isEmpty ? nil : loginResponses.removeFirst() }
            },
            requestHandler: { [self] request in
                if stateLock.holding({ blockGeminiAPI }) {
                    enteredGeminiAPI.signal()
                    _ = releaseGeminiAPI.wait(timeout: .now() + 5)
                }
                if request.url?.path.hasSuffix(":loadCodeAssist") == true {
                    return outcome(#"{"cloudaicompanionProject":"proj-mid"}"#)
                }
                return outcome("{}", 403)
            }
        )

        // 1. Poll 1: verified signed-in state.
        let initial = refresh(fetcher).gemini
        XCTAssertEqual(initial.accounts?.first?.email, "midlogout@example.test")
        XCTAssertFalse(fetcher.localEmailHints { ClusterCrypto.protectedQuotaID($0) }.isEmpty)

        // 2. Poll 2: before == .signedIn(A), after == .signedOut, while fetchGeminiFromAPI is blocked.
        stateLock.holding {
            loginResponses = [okA, signedOut]
            blockGeminiAPI = true
        }
        let done = expectation(description: "mid-logout refresh finishes")
        fetcher.refresh(force: true) { done.fulfill() }
        XCTAssertEqual(enteredGeminiAPI.wait(timeout: .now() + 3), .success)

        // While performRefresh is still blocked in fetchGeminiFromAPI, both localEmailHints and gemini must ALREADY be cleared!
        XCTAssertTrue(fetcher.localEmailHints { ClusterCrypto.protectedQuotaID($0) }.isEmpty)
        let midRefresh = StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot()).gemini
        XCTAssertNil(midRefresh.accounts)
        XCTAssertFalse(midRefresh.quota.hasWindows)

        releaseGeminiAPI.signal()
        wait(for: [done], timeout: 3)
    }

    func testGeminiUsagesDropsPreservedNoResetSnapshotPastSixHoursWithoutNewRefresh() throws {
        var now = Date()
        var loginData: Data? = Data("Signed in as readexpire@example.test (Google OAuth).".utf8)
        let fetcher = UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            claudeConfigProvider: { nil },
            claudeStatuslinePath: root.appendingPathComponent("missing-readexp").path,
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: root.appendingPathComponent("none-readexp").path,
            antigravityUsageProvider: {
                Data(#"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.75}]}]}}}"#.utf8)
            },
            antigravityLoginProvider: { loginData },
            antigravityRetryDelay: 60,
            pollTime: { now }
        )

        // Poll 1 at T0: verified snapshot with no reset_time.
        let seeded = refresh(fetcher).gemini
        XCTAssertEqual(seeded.accounts?.count, 1)
        XCTAssertEqual(seeded.weekly.percent, 25)

        // Poll 2 at T0 + 5h 59m 40s: double-.unknown preserves snapshot (< 6h).
        now = now.addingTimeInterval(6 * 3600 - 20)
        loginData = nil
        let stillValid = refresh(fetcher).gemini
        XCTAssertEqual(stillValid.accounts?.count, 1)
        XCTAssertEqual(stillValid.accounts?.first?.usage.weekly.percent, 25)
        XCTAssertTrue(stillValid.accounts?.first?.usage.isCached == true)

        // Advance pollTime by 30s (past 6h) and read directly via StatusService WITHOUT another refresh.
        now = now.addingTimeInterval(30)
        let expiredOnRead = StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot()).gemini
        XCTAssertNil(expiredOnRead.accounts, "Stale >6h no-resetAt cached snapshot must be dropped on read")
        XCTAssertFalse(expiredOnRead.quota.hasWindows)
    }

}
