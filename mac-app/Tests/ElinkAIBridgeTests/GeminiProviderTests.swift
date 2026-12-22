import XCTest
@testable import ElinkAIBridge

final class GeminiProviderTests: XCTestCase {
    func testGeminiFallbackOnlyWhenAPIHasNoWindowAndKeepsAPIError() {
        let now = Date()
        func window(_ percent: Double) -> UsageWindow {
            UsageWindow(percent: percent, resetMinutes: 60, resetAt: now.addingTimeInterval(3600))
        }
        let stale = ProviderUsage(primary: window(10), weekly: window(40),
                                  fetchedAt: now.addingTimeInterval(-1800))

        // API 只给了短窗口：不拿旧缓存的周窗口冒充本轮数据
        let partial = UsageFetcher.mergeGeminiFallback(
            live: ProviderUsage(primary: window(20), fetchedAt: now), stale: stale)
        XCTAssertEqual(partial.primary.percent, 20)
        XCTAssertNil(partial.weekly.percent)
        XCTAssertFalse(partial.isCached)

        // API 429：旧缓存兜底，标为缓存，错误保留给退避识别
        let fallback = UsageFetcher.mergeGeminiFallback(
            live: ProviderUsage(error: "Gemini usage HTTP 429"), stale: stale)
        XCTAssertTrue(fallback.isCached)
        XCTAssertEqual(fallback.weekly.percent, 40)
        XCTAssertEqual(fallback.error, "Gemini usage HTTP 429")

        // 内存里更新的 API 值不被更旧的缓存覆盖
        let newer = ProviderUsage(primary: window(30), weekly: window(50),
                                  fetchedAt: now.addingTimeInterval(-60))
        let kept = UsageFetcher.keepLastGood(old: newer, new: fallback)
        XCTAssertEqual(kept.primary.percent, 30)
        XCTAssertEqual(kept.error, "Gemini usage HTTP 429")
    }

    func testParsesGeminiFiveHourAndWeeklyQuotaBuckets() {
        let now = Date(timeIntervalSince1970: 1_783_933_200) // 2026-07-13T09:00:00Z
        let payload: [String: Any] = [
            "buckets": [
                [
                    "modelId": "gemini-2.5-pro",
                    "remainingFraction": 0.6,
                    "resetTime": "2026-07-13T12:00:00Z",
                    "window": "5h",
                ],
                [
                    "modelId": "gemini-2.5-flash",
                    "remainingFraction": 0.85,
                    "resetTime": "2026-07-13T13:00:00Z",
                    "window": "5h",
                ],
                [
                    "modelId": "gemini-2.5-pro",
                    "remainingFraction": 0.3,
                    "resetTime": "2026-07-18T09:00:00Z",
                    "window": "weekly",
                ],
            ]
        ]

        let usage = UsageFetcher.geminiUsage(payload, fetchedAt: now, now: now)
        XCTAssertEqual(usage.primary.percent ?? -1, 40.0, accuracy: 0.001)
        XCTAssertEqual(usage.primary.resetMinutes, 180)
        XCTAssertEqual(usage.weekly.percent ?? -1, 70.0, accuracy: 0.001)
        XCTAssertEqual(usage.weekly.resetMinutes, 5 * 24 * 60)
        XCTAssertEqual(usage.scopedLimits.count, 3)
        XCTAssertEqual(usage.scopedLimits[0].title, "Pro")
        XCTAssertEqual(usage.scopedLimits[1].title, "Flash")
    }

    func testGeminiMissingWeeklyWindowRemainsNil() {
        let now = Date(timeIntervalSince1970: 1_783_933_200)
        let payload: [String: Any] = [
            "buckets": [
                [
                    "modelId": "gemini-2.5-pro",
                    "remainingFraction": 0.75,
                    "resetTime": "2026-07-13T14:00:00Z",
                ]
            ]
        ]

        let usage = UsageFetcher.geminiUsage(payload, fetchedAt: now, now: now)
        XCTAssertEqual(usage.primary.percent ?? -1, 25.0, accuracy: 0.001)
        XCTAssertNil(usage.weekly.percent)
        XCTAssertTrue(usage.scopedLimits.isEmpty)
    }

    func testParsesGeminiOAuthCredentials() throws {
        let now = Date(timeIntervalSince1970: 1_783_933_200)
        let data = Data("""
        {
          "access_token": "ya29.test",
          "refresh_token": "1//refresh",
          "expiry_date": 1783936800000
        }
        """.utf8)
        let creds = try UsageFetcher.geminiCredentials(fileData: data).get()
        XCTAssertEqual(creds.accessToken, "ya29.test")
        XCTAssertEqual(creds.refreshToken, "1//refresh")
        XCTAssertTrue(creds.accessTokenIsValid(at: now))
        XCTAssertFalse(creds.accessTokenIsValid(at: now.addingTimeInterval(3600)))
    }

    /// Gemini CLI `.jsonl` 是操作日志：`$set.messages` 里的消息也要计入，
    /// 同一 id 只算一次，`$rewindTo` 回退掉的消息 token 已经花出去，照样计入。
    func testGeminiJSONLOperationLogCountsEveryMessageOnce() throws {
        func msg(_ id: String, _ output: Int) -> String {
            #"{"id":"\#(id)","timestamp":"2026-11-25T02:00:00Z","type":"gemini","model":"gemini-3.5-pro","content":"x","tokens":{"input":10,"output":\#(output),"total":\#(10 + output)}}"#
        }
        let lines = [
            #"{"sessionId":"s","projectHash":"h","startTime":"2026-11-25T01:59:00Z","kind":"main"}"#,
            #"{"$set":{"messages":[\#(msg("m1", 5))],"lastUpdated":"2026-11-25T02:00:00Z"}}"#,
            msg("m1", 5),
            msg("m2", 7),
            #"{"$patch":{"id":"m2","content":"y"}}"#,
            #"{"$rewindTo":"m2"}"#,
        ]
        let events = try XCTUnwrap(StatusService.geminiUsageEvents(
            data: Data(lines.joined(separator: "\n").utf8), isJSONL: true))
        XCTAssertEqual(events.map(\.tokens), [15, 17])
        XCTAssertEqual(Set(events.map(\.model)), ["gemini-3.5-pro"])
    }

    func testParsesGeminiSessionUsageEvents() throws {
        let data = Data("""
        {
          "sessionId": "sess-1",
          "messages": [
            {
              "id": "m1",
              "type": "gemini",
              "timestamp": "2026-07-13T09:00:00Z",
              "model": "gemini-2.5-pro",
              "tokens": {
                "input": 1000,
                "cached": 400,
                "output": 200,
                "thoughts": 50,
                "tool": 10,
                "total": 1260
              }
            }
          ]
        }
        """.utf8)
        let events = try XCTUnwrap(StatusService.geminiUsageEvents(data: data))
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].model, "gemini-2.5-pro")
        XCTAssertEqual(events[0].tokens, 1260)
        XCTAssertEqual(events[0].categories["input"], 610)
        XCTAssertEqual(events[0].categories["cache_read"], 400)
        XCTAssertEqual(events[0].categories["output"], 200)
        XCTAssertEqual(events[0].categories["reasoning"], 50)
    }

    func testBridgeSnapshotIncludesGeminiAndMenuBarWeeklyMax() throws {
        var snapshot = BridgeSnapshot()
        snapshot.gemini.state = "working"
        snapshot.gemini.primary.percent = 35
        snapshot.gemini.weekly.percent = 82
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: snapshot.jsonData()) as? [String: Any]
        )
        let gemini = try XCTUnwrap(json["gemini"] as? [String: Any])
        XCTAssertEqual(gemini["status"] as? String, "working")
        XCTAssertEqual(gemini["primary_pct"] as? Double, 35)
        XCTAssertEqual(gemini["weekly_pct"] as? Double, 82)
        XCTAssertEqual(
            MenuBarController.menuBarWeeklyPercent(
                claudeWeekly: 40, codexWeekly: 55, geminiWeekly: 82
            ),
            82
        )
    }

    func testParsesAntigravityStatuslineGeminiQuota() {
        let now = Date(timeIntervalSince1970: 1_783_933_200) // 2026-07-13T09:00:00Z
        let payload: [String: Any] = [
            "product": "antigravity",
            "quota": [
                "gemini-5h": [
                    "remaining_fraction": 0.85,
                    "reset_time": "2026-07-13T12:00:00Z",
                    "reset_in_seconds": 10800,
                ],
                "gemini-weekly": [
                    "remaining_fraction": 0.9378,
                    "reset_time": "2026-07-18T09:00:00Z",
                    "reset_in_seconds": 432000,
                ],
                "3p-5h": [
                    "remaining_fraction": 1.0,
                    "reset_time": "2026-07-13T14:00:00Z",
                    "reset_in_seconds": 17999,
                ],
                "3p-weekly": [
                    "remaining_fraction": 1.0,
                    "reset_time": "2026-07-20T09:00:00Z",
                    "reset_in_seconds": 604799,
                ],
                "claude-sonnet": [
                    "remaining_fraction": 0.1,
                    "reset_time": "2026-07-13T11:00:00Z",
                ],
            ],
        ]
        let usage = UsageFetcher.antigravityStatuslineGeminiUsage(payload, fetchedAt: now, now: now)
        XCTAssertEqual(usage.primary.percent ?? -1, 15.0, accuracy: 0.01)
        XCTAssertEqual(usage.primary.resetMinutes, 180)
        XCTAssertEqual(usage.weekly.percent ?? -1, 6.22, accuracy: 0.01)
        XCTAssertEqual(usage.weekly.resetMinutes, 5 * 24 * 60)
        // Claude/GPT 池单独成行，不影响 Gemini 的 5h / 7d；claude-sonnet 等未知键忽略
        XCTAssertEqual(usage.scopedLimits.map(\.id), ["3p-5h", "3p-weekly"])
        XCTAssertEqual(usage.scopedLimits[0].window.percent, 0)
        XCTAssertEqual(usage.scopedLimits[0].window.resetMinutes, 5 * 60)
        XCTAssertEqual(usage.scopedLimits[1].window.resetMinutes, 7 * 24 * 60)
    }

    func testAntigravityStatuslineShowsIdleAndActiveClaudeGPTQuota() throws {
        let now = Date(timeIntervalSince1970: 1_783_933_200) // 2026-07-13T09:00:00Z
        let data = Data("""
        {
          "quota": {
            "3p-5h": {"remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z", "reset_in_seconds": 0},
            "3p-weekly": {"remaining_fraction": 0.9029207, "reset_time": "2026-07-18T09:00:00Z"},
            "gemini-5h": {"remaining_fraction": 1, "reset_time": "2026-07-13T12:00:00Z", "disabled": true},
            "gemini-weekly": {"remaining_fraction": 0, "reset_time": "2026-07-16T09:00:00Z"}
          }
        }
        """.utf8)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        let usage = UsageFetcher.antigravityStatuslineGeminiUsage(payload, fetchedAt: now, now: now)

        XCTAssertNil(usage.primary.percent)
        XCTAssertEqual(usage.weekly.percent, 100)
        XCTAssertEqual(usage.scopedLimits.map(\.id), ["3p-5h", "3p-weekly"])
        // 没用过的 5h 窗口：0%、无活跃窗口，而不是整行消失
        XCTAssertEqual(usage.scopedLimits[0].window, UsageWindow(percent: 0))
        XCTAssertEqual(usage.scopedLimits[1].window.percent ?? -1, 9.71, accuracy: 0.01)
        XCTAssertEqual(usage.scopedLimits[1].window.resetMinutes, 5 * 24 * 60)
    }

    func testGeminiAPIResultDoesNotBorrowClaudeGPTQuotaFromAnUnboundStatusline() {
        let now = Date()
        let window = UsageWindow(percent: 20, resetMinutes: 60, resetAt: now.addingTimeInterval(3600))
        let thirdParty = ScopedLimit(id: "3p-weekly", title: "Claude/GPT 7d", window: window)
        let stale = ProviderUsage(weekly: window,
                                  scopedLimits: [ScopedLimit(id: "gemini-pro", title: "gemini-pro", window: window),
                                                 thirdParty],
                                  fetchedAt: now.addingTimeInterval(-1800))

        let merged = UsageFetcher.mergeGeminiFallback(
            live: ProviderUsage(primary: window, fetchedAt: now), stale: stale)

        XCTAssertNil(merged.weekly.percent)
        XCTAssertTrue(merged.scopedLimits.isEmpty)
        XCTAssertFalse(merged.isCached)
    }

    func testAntigravityStatuslineParsesExhaustedAndUnusedQuotaFromJSON() throws {
        let now = Date(timeIntervalSince1970: 1_783_933_200)
        let data = Data("""
        {
          "quota": {
            "gemini-5h": {"remaining_fraction": 1, "reset_time": "2026-07-13T12:00:00Z"},
            "gemini-weekly": {"remaining_fraction": 0, "reset_time": "2026-07-18T09:00:00Z"}
          }
        }
        """.utf8)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        let usage = UsageFetcher.antigravityStatuslineGeminiUsage(payload, fetchedAt: now, now: now)

        XCTAssertEqual(usage.primary.percent, 0)
        XCTAssertEqual(usage.weekly.percent, 100)
        XCTAssertEqual(usage.weekly.resetAt, now.addingTimeInterval(5 * 24 * 3600))
    }

    func testFlexibleDoubleRejectsJSONBooleansAndAcceptsNumbersAndNumericStrings() throws {
        let data = Data(#"{"enabled": true, "disabled": false, "fraction": 0.25, "string": " 0.75 "}"#.utf8)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertNil(UsageFetcher.flexibleDouble(payload["enabled"]))
        XCTAssertNil(UsageFetcher.flexibleDouble(payload["disabled"]))
        XCTAssertEqual(UsageFetcher.flexibleDouble(payload["fraction"]), 0.25)
        XCTAssertEqual(UsageFetcher.flexibleDouble(payload["string"]), 0.75)
    }

    func testParsesAntigravityTranscriptUsageAndPricesGeminiModels() throws {
        let jsonl = """
        {"step_index": 0, "type": "USER_INPUT", "created_at": "2026-11-25T02:19:20Z"}
        {"step_index": 1, "type": "PLANNER_RESPONSE", "created_at": "2026-11-25T02:19:29Z", "model": "gemini-4-neon-medium", "input_tokens": 1000000, "cache_read_tokens": 1000000, "output_tokens": 100000}
        {"step_index": 2, "type": "PLANNER_RESPONSE", "created_at": "2026-11-25T02:19:35Z", "model": "claude-opus-5-5", "input_tokens": 500000, "cache_read_tokens": 0, "output_tokens": 50000}
        """
        let events = try XCTUnwrap(
            StatusService.geminiUsageEvents(data: Data(jsonl.utf8), isJSONL: true)
        )
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].model, "gemini-4-neon")
        XCTAssertEqual(events[0].tokens, 2_100_000)
        // 1M input ($3.00) + 1M cache_read ($0.15) + 0.1M output ($1.50) = $4.65
        let cost = try XCTUnwrap(
            Pricing.cost(model: events[0].model, categories: events[0].categories, table: Pricing.builtIn)
        )
        XCTAssertEqual(cost, 4.65, accuracy: 0.001)
    }

    func testTieredGeminiModelPreservesPersistenceKeyAndResolvesFallbackAndOverride() throws {
        XCTAssertEqual(StatusService.normalizedGeminiModel("gemini-4-hydrogen-tiered-high"),
                       "gemini-4-hydrogen-tiered")

        let jsonl = """
        {"step_index": 1, "type": "PLANNER_RESPONSE", "created_at": "2026-11-25T02:19:29Z", "model": "gemini-4-hydrogen-tiered-high", "input_tokens": 1000000, "cache_read_tokens": 0, "output_tokens": 0}
        """
        let events = try XCTUnwrap(
            StatusService.geminiUsageEvents(data: Data(jsonl.utf8), isJSONL: true)
        )
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].model, "gemini-4-hydrogen-tiered")

        let builtInCost = try XCTUnwrap(
            Pricing.cost(model: events[0].model, categories: events[0].categories, table: Pricing.builtIn)
        )
        XCTAssertEqual(builtInCost, 1.50, accuracy: 0.000_001)
        let rows = events[0].categories.map { category, tokens in
            ModelCategoryUsage(day: "2026-11-25", provider: "gemini",
                               model: events[0].model, category: category, tokens: tokens)
        }
        let builtInTotal = Pricing.total(rows: rows, table: Pricing.builtIn)
        XCTAssertEqual(builtInTotal.cost, 1.50, accuracy: 0.000_001)
        XCTAssertTrue(builtInTotal.unpriced.isEmpty)

        let overridePath = NSTemporaryDirectory() + "elink-tiered-override-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: overridePath) }
        try #"{"gemini-4-hydrogen-tiered": {"input": 9, "output": 45, "cache_read": 0.9, "cache_write": 0}}"#
            .write(toFile: overridePath, atomically: true, encoding: .utf8)
        let overrideTable = Pricing.table(overridePath: overridePath)
        let overrideCost = try XCTUnwrap(
            Pricing.cost(model: events[0].model, categories: events[0].categories, table: overrideTable)
        )
        XCTAssertEqual(overrideCost, 9.0, accuracy: 0.000_001)
    }

    func testUsageFetcherGeminiReadsFresherAntigravityStatuslineWithoutWaitingForTimer() throws {
        let tempPath = NSTemporaryDirectory() + "elink-agy-statusline-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: tempPath) }

        let now = Date()
        let formatter = ISO8601DateFormatter()
        let fiveHourReset = formatter.string(from: now.addingTimeInterval(3 * 3600))
        let weeklyReset = formatter.string(from: now.addingTimeInterval(5 * 24 * 3600))

        func writeStatusline(fiveHourRemaining: Double, weeklyRemaining: Double, mtime: Date) throws {
            let body = """
            {
              "quota": {
                "gemini-5h": {"remaining_fraction": \(fiveHourRemaining), "reset_time": "\(fiveHourReset)"},
                "gemini-weekly": {"remaining_fraction": \(weeklyRemaining), "reset_time": "\(weeklyReset)"}
              }
            }
            """
            try Data(body.utf8).write(to: URL(fileURLWithPath: tempPath))
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: tempPath)
        }

        try writeStatusline(fiveHourRemaining: 0.8, weeklyRemaining: 0.9, mtime: now.addingTimeInterval(-60))
        let fetcher = UsageFetcher(antigravityStatuslinePath: tempPath)

        let first = fetcher.gemini
        XCTAssertEqual(first.primary.percent ?? -1, 20.0, accuracy: 0.01)
        XCTAssertEqual(first.weekly.percent ?? -1, 10.0, accuracy: 0.01)
        XCTAssertFalse(first.isCached)

        // 更新本地 statusLine 文件后，不等待 120s 定时器即可读到最新值
        try writeStatusline(fiveHourRemaining: 0.35, weeklyRemaining: 0.62, mtime: now.addingTimeInterval(-5))
        let second = fetcher.gemini
        XCTAssertEqual(second.primary.percent ?? -1, 65.0, accuracy: 0.01)
        XCTAssertEqual(second.weekly.percent ?? -1, 38.0, accuracy: 0.01)
        XCTAssertFalse(second.isCached)

        // 超过新鲜期（10 分钟）的旧文件不会覆盖内存里更新鲜的数值
        try writeStatusline(fiveHourRemaining: 0.99, weeklyRemaining: 0.99, mtime: now.addingTimeInterval(-900))
        let third = fetcher.gemini
        XCTAssertEqual(third.primary.percent ?? -1, 65.0, accuracy: 0.01)
        XCTAssertEqual(third.weekly.percent ?? -1, 38.0, accuracy: 0.01)
    }

    func testParsesAntigravityCLIUsageJSON() throws {
        let now = Date(timeIntervalSince1970: 1_783_933_200) // 2026-07-13T09:00:00Z
        let data = Data("""
        {
          "conversation_id": "",
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "window": "weekly",
                      "remaining_fraction": 0.44707545,
                      "reset_time": "2026-07-18T09:00:00Z"
                    },
                    {
                      "id": "gemini-5h",
                      "window": "5h",
                      "remaining_fraction": 0.6805532,
                      "reset_time": "2026-07-13T12:00:00Z"
                    }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {
                      "id": "3p-weekly",
                      "window": "weekly",
                      "remaining_fraction": 0,
                      "reset_time": "2026-07-17T09:00:00Z"
                    },
                    {
                      "id": "3p-5h",
                      "window": "5h",
                      "disabled": true,
                      "remaining_fraction": 1
                    }
                  ]
                }
              ]
            }
          }
        }
        """.utf8)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        let usage = try XCTUnwrap(UsageFetcher.antigravityCLIUsage(payload, fetchedAt: now, now: now))
        XCTAssertEqual(usage.primary.percent ?? -1, 31.94, accuracy: 0.01)
        XCTAssertEqual(usage.primary.resetMinutes, 180)
        XCTAssertEqual(usage.weekly.percent ?? -1, 55.29, accuracy: 0.01)
        XCTAssertEqual(usage.weekly.resetMinutes, 5 * 24 * 60)
        XCTAssertEqual(usage.scopedLimits.map(\.id), ["3p-weekly"])
        XCTAssertEqual(usage.scopedLimits[0].window.percent, 100)
        XCTAssertEqual(usage.scopedLimits[0].window.resetMinutes, 4 * 24 * 60)
        XCTAssertFalse(usage.isCached)

        var failed = payload
        failed["status"] = "ERROR"
        XCTAssertNil(UsageFetcher.antigravityCLIUsage(failed, fetchedAt: now, now: now))
    }

    func testAntigravityBinaryDiscoveryPrefersPathThenCandidates() {
        let fromPath = UsageFetcher.antigravityBinary(
            candidates: ["/opt/homebrew/bin/agy"],
            pathEnv: "/custom/bin:/usr/bin",
            isExecutable: { $0 == "/custom/bin/agy" || $0 == "/opt/homebrew/bin/agy" }
        )
        XCTAssertEqual(fromPath, "/custom/bin/agy")

        let fromCandidate = UsageFetcher.antigravityBinary(
            candidates: ["/opt/homebrew/bin/agy"],
            pathEnv: "/usr/bin:/bin",
            isExecutable: { $0 == "/opt/homebrew/bin/agy" }
        )
        XCTAssertEqual(fromCandidate, "/opt/homebrew/bin/agy")

        let missing = UsageFetcher.antigravityBinary(
            candidates: ["/opt/homebrew/bin/agy"],
            pathEnv: "/usr/bin",
            isExecutable: { _ in false }
        )
        XCTAssertNil(missing)
    }

    func testFetchGeminiPrefersAntigravityCLIOverStatuslineAndFallsBackWhenCLINil() throws {
        let tempPath = NSTemporaryDirectory() + "elink-agy-cli-fallback-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: tempPath) }

        let now = Date()
        let formatter = ISO8601DateFormatter()
        let fiveHourReset = formatter.string(from: now.addingTimeInterval(3 * 3600))
        let weeklyReset = formatter.string(from: now.addingTimeInterval(5 * 24 * 3600))
        let statuslineBody = """
        {
          "quota": {
            "gemini-5h": {"remaining_fraction": 0.9, "reset_time": "\(fiveHourReset)"},
            "gemini-weekly": {"remaining_fraction": 0.8, "reset_time": "\(weeklyReset)"}
          }
        }
        """
        try Data(statuslineBody.utf8).write(to: URL(fileURLWithPath: tempPath))
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-30)], ofItemAtPath: tempPath
        )

        let cliData = Data("""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-5h", "remaining_fraction": 0.68, "reset_time": "\(fiveHourReset)"},
                    {"id": "gemini-weekly", "remaining_fraction": 0.45, "reset_time": "\(weeklyReset)"}
                  ]
                }
              ]
            }
          }
        }
        """.utf8)

        let cliFetcher = UsageFetcher(
            claudeTokenProvider: { .failure(.claudeKeychainUnavailable) },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: tempPath,
            antigravityUsageProvider: { cliData },
            requestHandler: { _ in nil }
        )
        let cliDone = expectation(description: "cli refresh")
        cliFetcher.refresh(force: true) { cliDone.fulfill() }
        wait(for: [cliDone], timeout: 5)
        XCTAssertEqual(cliFetcher.gemini.primary.percent ?? -1, 32.0, accuracy: 0.01)
        XCTAssertEqual(cliFetcher.gemini.weekly.percent ?? -1, 55.0, accuracy: 0.01)
        XCTAssertFalse(cliFetcher.gemini.isCached)

        // CLI 不可用时平滑回退到本地 statusLine 缓存
        let fallbackFetcher = UsageFetcher(
            claudeTokenProvider: { .failure(.claudeKeychainUnavailable) },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: tempPath,
            antigravityUsageProvider: { nil },
            requestHandler: { _ in nil }
        )
        let fallbackDone = expectation(description: "fallback refresh")
        fallbackFetcher.refresh(force: true) { fallbackDone.fulfill() }
        wait(for: [fallbackDone], timeout: 5)
        XCTAssertEqual(fallbackFetcher.gemini.primary.percent ?? -1, 10.0, accuracy: 0.01)
        XCTAssertEqual(fallbackFetcher.gemini.weekly.percent ?? -1, 20.0, accuracy: 0.01)
        XCTAssertFalse(fallbackFetcher.gemini.isCached)
    }

    func testAnonymousAntigravityCLIUsesOnlyFreshSelfIdentifyingStatuslineSnapshot() throws {
        let path = NSTemporaryDirectory() + "elink-agy-owner-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let now = Date()
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(3600))
        let cli = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[
          {"id":"gemini-5h","remaining_fraction":0.6,"reset_time":"\(reset)"},
          {"id":"gemini-weekly","remaining_fraction":0.1,"reset_time":"\(reset)"}
        ]}]}}}
        """
        var cliJSON = cli
        let fetcher = UsageFetcher(
            claudeTokenProvider: { .failure(.claudeKeychainUnavailable) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: path,
            antigravityUsageProvider: { Data(cliJSON.utf8) },
            requestHandler: { _ in nil }
        )
        func update() -> ProviderUsage {
            let done = expectation(description: "Gemini update")
            fetcher.refresh(force: true) { done.fulfill() }
            wait(for: [done], timeout: 5)
            return fetcher.gemini
        }
        func write(email: String, modified: Date) throws {
            let body = """
            {"email":"\(email)","quota":{"gemini-weekly":{"remaining_fraction":0.75,"reset_time":"\(reset)"}}}
            """
            try Data(body.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path)
        }
        let fresh = now.addingTimeInterval(-60)
        try write(email: "work@example.test", modified: fresh)
        let attributed = update()
        XCTAssertEqual(attributed.quotaOwnerID, QuotaIdentity.antigravity(email: "work@example.test"))
        XCTAssertEqual(attributed.weekly.percent ?? -1, 25, accuracy: 0.001)
        XCTAssertNil(attributed.primary.percent, "Never borrow the anonymous CLI's 5h window")
        XCTAssertEqual(try XCTUnwrap(attributed.fetchedAt).timeIntervalSince1970,
                       fresh.timeIntervalSince1970, accuracy: 0.01)
        XCTAssertTrue(attributed.isCached)
        let snapshot = StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot())
        XCTAssertNotNil(snapshot.gemini.accounts?.first)
        XCTAssertFalse(String(decoding: snapshot.jsonData(), as: UTF8.self).contains("work@example.test"))

        try write(email: "work@example.test", modified: now.addingTimeInterval(-900))
        let stale = update()
        XCTAssertNil(stale.quotaOwnerID)
        XCTAssertEqual(stale.weekly.percent ?? -1, 90, accuracy: 0.001)

        try write(email: "work@example.test", modified: fresh)
        cliJSON = cli.replacingOccurrences(of: #"{"status":"SUCCESS","#,
                                           with: #"{"email":"personal@example.test","status":"SUCCESS","#)
        let identifiedLive = update()
        XCTAssertEqual(identifiedLive.quotaOwnerID, QuotaIdentity.antigravity(email: "personal@example.test"))
        XCTAssertEqual(identifiedLive.weekly.percent ?? -1, 90, accuracy: 0.001)
        XCTAssertFalse(identifiedLive.isCached)
    }

    func testAntigravityCLIUnusedGeminiBucketsUpdateFromExhaustedAccount() throws {
        let now = Date(timeIntervalSince1970: 1_783_933_200) // 2026-07-13T09:00:00Z
        let stalePastPayload: [String: Any] = [
            "quota": [
                "gemini-5h": [
                    "remaining_fraction": 1.0,
                    "reset_time": "2026-07-12T12:00:00Z",
                ],
                "gemini-weekly": [
                    "remaining_fraction": 1.0,
                    "reset_time": "2026-07-12T12:00:00Z",
                ],
            ]
        ]
        // 真实过期的历史窗口仍应丢弃，不能被当成未使用的 0%
        let staleUsage = UsageFetcher.antigravityStatuslineGeminiUsage(
            stalePastPayload, fetchedAt: now, now: now
        )
        XCTAssertNil(staleUsage.primary.percent)
        XCTAssertNil(staleUsage.weekly.percent)

        let futureWeeklyReset = ISO8601DateFormatter().string(
            from: Date().addingTimeInterval(5 * 24 * 3600)
        )
        let exhaustedCLI = Data("""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-5h", "disabled": true, "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"},
                    {"id": "gemini-weekly", "remaining_fraction": 0, "reset_time": "\(futureWeeklyReset)"}
                  ]
                }
              ]
            }
          }
        }
        """.utf8)
        let freshAccountCLI = Data("""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-5h", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"},
                    {"id": "gemini-weekly", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"}
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"id": "3p-5h", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"},
                    {"id": "3p-weekly", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"}
                  ]
                }
              ]
            }
          }
        }
        """.utf8)

        var currentCLI = exhaustedCLI
        let missingPath = NSTemporaryDirectory() + "elink-missing-\(UUID().uuidString).json"
        let fetcher = UsageFetcher(
            claudeTokenProvider: { .failure(.claudeKeychainUnavailable) },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: missingPath,
            antigravityUsageProvider: { currentCLI },
            requestHandler: { _ in nil }
        )

        let first = expectation(description: "exhausted account")
        fetcher.refresh(force: true) { first.fulfill() }
        wait(for: [first], timeout: 5)
        XCTAssertNil(fetcher.gemini.primary.percent)
        XCTAssertEqual(fetcher.gemini.weekly.percent, 100)

        // 切到未发过请求的新账号后，1970 零值重置时间应解析为 0%，覆盖旧账号的 100%
        currentCLI = freshAccountCLI
        let second = expectation(description: "fresh account")
        fetcher.refresh(force: true) { second.fulfill() }
        wait(for: [second], timeout: 5)
        XCTAssertEqual(fetcher.gemini.primary, UsageWindow(percent: 0))
        XCTAssertEqual(fetcher.gemini.weekly, UsageWindow(percent: 0))
        XCTAssertEqual(fetcher.gemini.scopedLimits.map(\.id), ["3p-5h", "3p-weekly"])
        XCTAssertFalse(fetcher.gemini.isCached)
    }

    func testGeminiAPIFallbackInvalidatesTokenAndProjectCacheOnAccountSwitch() throws {
        let envKeys = [
            "GEMINI_OAUTH_CLIENT_ID",
            "GEMINI_OAUTH_CLIENT_SECRET",
            "GOOGLE_CLOUD_PROJECT",
            "GOOGLE_CLOUD_PROJECT_ID",
        ]
        var savedEnv: [String: String] = [:]
        for key in envKeys {
            if let value = ProcessInfo.processInfo.environment[key] {
                savedEnv[key] = value
            }
        }
        setenv("GEMINI_OAUTH_CLIENT_ID", "test-client-id", 1)
        setenv("GEMINI_OAUTH_CLIENT_SECRET", "test-client-secret", 1)
        unsetenv("GOOGLE_CLOUD_PROJECT")
        unsetenv("GOOGLE_CLOUD_PROJECT_ID")
        defer {
            for key in envKeys {
                if let value = savedEnv[key] {
                    setenv(key, value, 1)
                } else {
                    unsetenv(key)
                }
            }
        }

        let expired = Date().addingTimeInterval(-3600)
        let futureReset = ISO8601DateFormatter().string(
            from: Date().addingTimeInterval(3 * 3600)
        )
        var currentCreds: Result<UsageFetcher.GeminiCredentials, UsageFetcher.CredentialError>? = .success(
            UsageFetcher.GeminiCredentials(
                accessToken: "expired-a",
                refreshToken: "refresh-a",
                expiresAt: expired
            )
        )

        var tokenRefreshCalls: [String] = []
        var loadCodeAssistAuths: [String] = []
        var quotaCalls: [(auth: String, project: String?)] = []

        let missingPath = NSTemporaryDirectory() + "elink-missing-\(UUID().uuidString).json"
        let fetcher = UsageFetcher(
            claudeTokenProvider: { .failure(.claudeKeychainUnavailable) },
            geminiCredentialsProvider: { currentCreds },
            antigravityStatuslinePath: missingPath,
            antigravityUsageProvider: { nil },
            requestHandler: { request in
                let url = request.url?.absoluteString ?? ""
                if url == "https://oauth2.googleapis.com/token" {
                    let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                    tokenRefreshCalls.append(body)
                    let token = body.contains("refresh-b") ? "refreshed-b" : "refreshed-a"
                    let data = Data(#"{"access_token":"\#(token)","expires_in":3600}"#.utf8)
                    return UsageFetcher.HTTPOutcome(data: data, status: 200, retryAfter: nil)
                }
                if url.hasSuffix(":loadCodeAssist") {
                    let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                    loadCodeAssistAuths.append(auth)
                    let project = auth == "Bearer refreshed-b" ? "project-b" : "project-a"
                    let data = Data(#"{"cloudaicompanionProject":"\#(project)"}"#.utf8)
                    return UsageFetcher.HTTPOutcome(data: data, status: 200, retryAfter: nil)
                }
                if url.hasSuffix(":retrieveUserQuota") {
                    let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                    let bodyJSON = request.httpBody
                        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    let project = bodyJSON?["project"] as? String
                    quotaCalls.append((auth: auth, project: project))
                    let remaining = (auth == "Bearer refreshed-b" && project == "project-b") ? 0.95 : 0.10
                    let data = Data("""
                    {
                      "buckets": [
                        {
                          "modelId": "gemini-2.5-pro",
                          "remainingFraction": \(remaining),
                          "resetTime": "\(futureReset)",
                          "window": "5h"
                        }
                      ]
                    }
                    """.utf8)
                    return UsageFetcher.HTTPOutcome(data: data, status: 200, retryAfter: nil)
                }
                return nil
            }
        )

        // 第 1 轮：账号 A 刷新 token 并解析 project-a
        let r1 = expectation(description: "account A first")
        fetcher.refresh(force: true) { r1.fulfill() }
        wait(for: [r1], timeout: 5)
        XCTAssertEqual(fetcher.gemini.primary.percent ?? -1, 90.0, accuracy: 0.01)
        XCTAssertEqual(tokenRefreshCalls.count, 1)
        XCTAssertEqual(loadCodeAssistAuths, ["Bearer refreshed-a"])
        XCTAssertEqual(quotaCalls.last?.auth, "Bearer refreshed-a")
        XCTAssertEqual(quotaCalls.last?.project, "project-a")

        // 第 2 轮：仍是账号 A，复用内存里的 refreshed token 与 project-a
        let r2 = expectation(description: "account A cached")
        fetcher.refresh(force: true) { r2.fulfill() }
        wait(for: [r2], timeout: 5)
        XCTAssertEqual(tokenRefreshCalls.count, 1)
        XCTAssertEqual(loadCodeAssistAuths, ["Bearer refreshed-a"])
        XCTAssertEqual(quotaCalls.count, 2)
        XCTAssertEqual(quotaCalls.last?.project, "project-a")

        // 第 3 轮：切换到账号 B，立即失效旧 token / project 缓存并拉取账号 B 配额
        currentCreds = .success(
            UsageFetcher.GeminiCredentials(
                accessToken: "expired-b",
                refreshToken: "refresh-b",
                expiresAt: expired
            )
        )
        let r3 = expectation(description: "account B")
        fetcher.refresh(force: true) { r3.fulfill() }
        wait(for: [r3], timeout: 5)
        XCTAssertEqual(fetcher.gemini.primary.percent ?? -1, 5.0, accuracy: 0.01)
        XCTAssertEqual(tokenRefreshCalls.count, 2)
        XCTAssertEqual(loadCodeAssistAuths, ["Bearer refreshed-a", "Bearer refreshed-b"])
        XCTAssertEqual(quotaCalls.last?.auth, "Bearer refreshed-b")
        XCTAssertEqual(quotaCalls.last?.project, "project-b")
    }

    func testGeminiCLILoadCodeAssistExtractsPaidAndCurrentTierPlan() throws {
        let envKeys = ["GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT_ID"]
        var savedEnv: [String: String] = [:]
        for key in envKeys {
            if let value = ProcessInfo.processInfo.environment[key] {
                savedEnv[key] = value
                unsetenv(key)
            }
        }
        defer {
            for key in envKeys {
                if let value = savedEnv[key] { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }

        let futureReset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3 * 3600))
        func fetchPlan(loadCodeAssistJSON: String) -> String? {
            let fetcher = UsageFetcher(
                claudeTokenProvider: { .failure(.claudeKeychainUnavailable) },
                codexCredentialsProvider: { .failure(.missingCodexFile) },
                geminiCredentialsProvider: {
                    .success(.init(accessToken: "valid-token", refreshToken: nil,
                                   expiresAt: Date().addingTimeInterval(3600), quotaSubject: "sub-plan"))
                },
                antigravityStatuslinePath: NSTemporaryDirectory() + "elink-missing-\(UUID().uuidString).json",
                antigravityUsageProvider: { nil },
                requestHandler: { request in
                    let url = request.url?.absoluteString ?? ""
                    if url.hasSuffix(":loadCodeAssist") {
                        return UsageFetcher.HTTPOutcome(data: Data(loadCodeAssistJSON.utf8), status: 200, retryAfter: nil)
                    }
                    let quota = """
                    {"buckets":[{"modelId":"gemini-2.5-pro","remainingFraction":0.6,"resetTime":"\(futureReset)","window":"5h"}]}
                    """
                    return UsageFetcher.HTTPOutcome(data: Data(quota.utf8), status: 200, retryAfter: nil)
                }
            )
            let done = expectation(description: "gemini plan refresh")
            fetcher.refresh(force: true) { done.fulfill() }
            wait(for: [done], timeout: 5)
            return fetcher.gemini.plan
        }

        XCTAssertEqual(
            fetchPlan(loadCodeAssistJSON: #"{"cloudaicompanionProject":"proj-1","paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"},"currentTier":{"id":"free-tier","name":"Free"}}"#),
            "Pro"
        )
        XCTAssertEqual(
            fetchPlan(loadCodeAssistJSON: #"{"cloudaicompanionProject":"proj-2","currentTier":{"id":"standard-tier","name":"Gemini Code Assist Standard"}}"#),
            "Standard"
        )
        XCTAssertEqual(
            fetchPlan(loadCodeAssistJSON: #"{"cloudaicompanionProject":"proj-3","currentTier":{"id":"free-tier"}}"#),
            "Free"
        )
    }

    func testGeminiCLIWithEnvProjectLoadsPlanAndDoesNotLeakAcrossProjects() throws {
        let envKeys = ["GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT_ID"]
        var savedEnv: [String: String] = [:]
        for key in envKeys {
            if let value = ProcessInfo.processInfo.environment[key] {
                savedEnv[key] = value
                unsetenv(key)
            }
        }
        defer {
            for key in envKeys {
                if let value = savedEnv[key] { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }

        let futureReset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3 * 3600))
        var requestedProjects: [String?] = []
        var loadResponse: (String?) -> String? = { project in
            if project == "proj-a" {
                return #"{"cloudaicompanionProject":"proj-a","paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#
            }
            // Simulate backend returning proj-a's tier even though proj-b was requested.
            return #"{"cloudaicompanionProject":"proj-a","paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#
        }
        let fetcher = UsageFetcher(
            claudeTokenProvider: { .failure(.claudeKeychainUnavailable) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            geminiCredentialsProvider: {
                .success(.init(accessToken: "valid-token", refreshToken: nil,
                               expiresAt: Date().addingTimeInterval(3600), quotaSubject: "sub-env"))
            },
            antigravityStatuslinePath: NSTemporaryDirectory() + "elink-missing-\(UUID().uuidString).json",
            antigravityUsageProvider: { nil },
            requestHandler: { request in
                let url = request.url?.absoluteString ?? ""
                if url.hasSuffix(":loadCodeAssist") {
                    let body = request.httpBody
                        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    let project = body?["cloudaicompanionProject"] as? String
                    requestedProjects.append(project)
                    guard let json = loadResponse(project) else { return nil }
                    return UsageFetcher.HTTPOutcome(data: Data(json.utf8), status: 200, retryAfter: nil)
                }
                let quota = """
                {"buckets":[{"modelId":"gemini-2.5-pro","remainingFraction":0.6,"resetTime":"\(futureReset)","window":"5h"}]}
                """
                return UsageFetcher.HTTPOutcome(data: Data(quota.utf8), status: 200, retryAfter: nil)
            }
        )

        func runRefresh() -> ProviderUsage {
            let done = expectation(description: "env gemini refresh")
            fetcher.refresh(force: true) { done.fulfill() }
            wait(for: [done], timeout: 5)
            return fetcher.gemini
        }

        // 1. GOOGLE_CLOUD_PROJECT=proj-a loads plan "Pro" and sets primaryIsFiveHour == false.
        setenv("GOOGLE_CLOUD_PROJECT", "proj-a", 1)
        let first = runRefresh()
        XCTAssertEqual(first.plan, "Pro")
        XCTAssertEqual(first.primaryIsFiveHour, false)
        XCTAssertEqual(requestedProjects, ["proj-a"])

        // 2. Switching to proj-b where server replies with proj-a must NOT attach proj-a's plan.
        setenv("GOOGLE_CLOUD_PROJECT", "proj-b", 1)
        let mismatched = runRefresh()
        XCTAssertNil(mismatched.plan, "Must not leak proj-a plan onto proj-b")
        XCTAssertEqual(requestedProjects, ["proj-a", "proj-b"])

        // 3. Switching to proj-c where loadCodeAssist fails must NOT leak cached plan either.
        loadResponse = { _ in nil }
        setenv("GOOGLE_CLOUD_PROJECT", "proj-c", 1)
        let failedLoad = runRefresh()
        XCTAssertNil(failedLoad.plan)
        XCTAssertEqual(failedLoad.primary.percent ?? -1, 40.0, accuracy: 0.01)
    }

    func testGeminiCLIDoesNotPairProjectlessPlanWithStaleCachedProject() throws {
        let envKeys = ["GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT_ID"]
        var savedEnv: [String: String] = [:]
        for key in envKeys {
            if let value = ProcessInfo.processInfo.environment[key] {
                savedEnv[key] = value
                unsetenv(key)
            }
        }
        defer {
            for key in envKeys {
                if let value = savedEnv[key] { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }

        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let futureReset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3 * 3600))
        var loadReply: String? = #"{"cloudaicompanionProject":"proj-a","paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#
        var quotaProjects: [String?] = []
        let missing = NSTemporaryDirectory() + "elink-missing-\(UUID().uuidString).json"
        let fetcher = UsageFetcher(
            claudeTokenProvider: { .failure(.claudeKeychainUnavailable) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            geminiCredentialsProvider: {
                .success(.init(accessToken: "valid-token", refreshToken: nil,
                               expiresAt: Date().addingTimeInterval(7200), quotaSubject: "sub-projectless"))
            },
            antigravityStatuslinePath: missing,
            antigravityUsageProvider: { nil },
            pollTime: { now },
            requestHandler: { request in
                let url = request.url?.absoluteString ?? ""
                if url.hasSuffix(":loadCodeAssist") {
                    guard let json = loadReply else { return nil }
                    return UsageFetcher.HTTPOutcome(data: Data(json.utf8), status: 200, retryAfter: nil)
                }
                let body = request.httpBody
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                quotaProjects.append(body?["project"] as? String)
                let quota = """
                {"buckets":[{"modelId":"gemini-2.5-pro","remainingFraction":0.6,"resetTime":"\(futureReset)","window":"5h"}]}
                """
                return UsageFetcher.HTTPOutcome(data: Data(quota.utf8), status: 200, retryAfter: nil)
            }
        )

        // 1. Initial load returns proj-a + Pro.
        let first = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertEqual(first.plan, "Pro")
        XCTAssertEqual(quotaProjects, ["proj-a"])

        // 2. After cache TTL expires (>1h), loadCodeAssist fails (network error):
        //    keep prior proj-a for quota request, but do NOT attach stale Pro plan.
        now = now.addingTimeInterval(3601)
        loadReply = nil
        let failed = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertNil(failed.plan)
        XCTAssertEqual(quotaProjects, ["proj-a", "proj-a"])

        // 3. Next loadCodeAssist returns plan Free with NO cloudaicompanionProject:
        //    quota request must NOT pair Free with stale proj-a.
        now = now.addingTimeInterval(60)
        loadReply = #"{"currentTier":{"id":"free-tier","name":"Free"}}"#
        let downgraded = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertEqual(downgraded.plan, "Free")
        XCTAssertEqual(quotaProjects.count, 3)
        XCTAssertNil(quotaProjects[2], "Must not pair project-less Free plan with stale cached proj-a")
    }

    func testGeminiCLILoadCodeAssistRespectsRetryAfterBackoff() throws {
        let envKeys = ["GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT_ID"]
        var savedEnv: [String: String] = [:]
        for key in envKeys {
            if let value = ProcessInfo.processInfo.environment[key] {
                savedEnv[key] = value
                unsetenv(key)
            }
        }
        defer {
            for key in envKeys {
                if let value = savedEnv[key] { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        setenv("GOOGLE_CLOUD_PROJECT", "proj-backoff", 1)

        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let futureReset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3 * 3600))
        var loadCalls = 0
        let missing = NSTemporaryDirectory() + "elink-missing-\(UUID().uuidString).json"
        let fetcher = UsageFetcher(
            claudeTokenProvider: { .failure(.claudeKeychainUnavailable) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            geminiCredentialsProvider: {
                .success(.init(accessToken: "valid-token", refreshToken: nil,
                               expiresAt: Date().addingTimeInterval(7200), quotaSubject: "sub-backoff"))
            },
            antigravityStatuslinePath: missing,
            antigravityUsageProvider: { nil },
            pollTime: { now },
            requestHandler: { request in
                let url = request.url?.absoluteString ?? ""
                if url.hasSuffix(":loadCodeAssist") {
                    loadCalls += 1
                    if loadCalls == 1 {
                        return UsageFetcher.HTTPOutcome(data: Data("{}".utf8), status: 429, retryAfter: 600)
                    }
                    let json = #"{"cloudaicompanionProject":"proj-backoff","paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#
                    return UsageFetcher.HTTPOutcome(data: Data(json.utf8), status: 200, retryAfter: nil)
                }
                let quota = """
                {"buckets":[{"modelId":"gemini-2.5-pro","remainingFraction":0.5,"resetTime":"\(futureReset)","window":"5h"}]}
                """
                return UsageFetcher.HTTPOutcome(data: Data(quota.utf8), status: 200, retryAfter: nil)
            }
        )

        // t=0: loadCodeAssist returns 429 with Retry-After: 600; quota succeeds.
        let r1 = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertNil(r1.plan)
        XCTAssertEqual(r1.primary.percent ?? -1, 50.0, accuracy: 0.01)
        XCTAssertEqual(loadCalls, 1)

        // t=+120s: still inside Retry-After window -> must NOT call loadCodeAssist again.
        now = now.addingTimeInterval(120)
        let r2 = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertNil(r2.plan)
        XCTAssertEqual(loadCalls, 1)

        // t=+601s from t=0: backoff expired -> retries loadCodeAssist and picks up Pro.
        now = now.addingTimeInterval(481)
        let r3 = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertEqual(r3.plan, "Pro")
        XCTAssertEqual(loadCalls, 2)
    }

    func testGeminiCLILoadCodeAssistBackoffIsScopedByCredentialIdentity() throws {
        let envKeys = ["GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT_ID"]
        var savedEnv: [String: String] = [:]
        for key in envKeys {
            if let value = ProcessInfo.processInfo.environment[key] {
                savedEnv[key] = value
                unsetenv(key)
            }
        }
        defer {
            for key in envKeys {
                if let value = savedEnv[key] { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }

        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let futureReset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3 * 3600))
        var currentCreds = UsageFetcher.GeminiCredentials(
            accessToken: "token-a",
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(7200),
            quotaSubject: "sub-a"
        )
        var loadTokens: [String] = []
        let missing = NSTemporaryDirectory() + "elink-missing-\(UUID().uuidString).json"
        let fetcher = UsageFetcher(
            claudeTokenProvider: { .failure(.claudeKeychainUnavailable) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            geminiCredentialsProvider: { .success(currentCreds) },
            antigravityStatuslinePath: missing,
            antigravityUsageProvider: { nil },
            pollTime: { now },
            requestHandler: { request in
                let url = request.url?.absoluteString ?? ""
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                if url.hasSuffix(":loadCodeAssist") {
                    loadTokens.append(auth)
                    if auth == "Bearer token-a" && loadTokens.filter({ $0 == "Bearer token-a" }).count == 1 {
                        return UsageFetcher.HTTPOutcome(data: Data("{}".utf8), status: 429, retryAfter: 600)
                    }
                    let json = #"{"cloudaicompanionProject":"proj-\#(auth == "Bearer token-a" ? "a" : "b")","paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#
                    return UsageFetcher.HTTPOutcome(data: Data(json.utf8), status: 200, retryAfter: nil)
                }
                let quota = """
                {"buckets":[{"modelId":"gemini-2.5-pro","remainingFraction":0.5,"resetTime":"\(futureReset)","window":"5h"}]}
                """
                return UsageFetcher.HTTPOutcome(data: Data(quota.utf8), status: 200, retryAfter: nil)
            }
        )

        // Account A hits 429 on :loadCodeAssist.
        let a1 = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertNil(a1.plan)
        XCTAssertEqual(loadTokens, ["Bearer token-a"])

        // Switching to Account B must NOT be blocked by Account A's 429.
        currentCreds = UsageFetcher.GeminiCredentials(
            accessToken: "token-b",
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(7200),
            quotaSubject: "sub-b"
        )
        let b1 = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertEqual(b1.plan, "Pro")
        XCTAssertEqual(loadTokens, ["Bearer token-a", "Bearer token-b"])

        // Switching back to Account A inside backoff still skips :loadCodeAssist.
        currentCreds = UsageFetcher.GeminiCredentials(
            accessToken: "token-a",
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(7200),
            quotaSubject: "sub-a"
        )
        now = now.addingTimeInterval(120)
        let a2 = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertNil(a2.plan)
        XCTAssertEqual(loadTokens, ["Bearer token-a", "Bearer token-b"])

        // After Account A's backoff expires, A retries and succeeds.
        now = now.addingTimeInterval(481)
        let a3 = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertEqual(a3.plan, "Pro")
        XCTAssertEqual(loadTokens, ["Bearer token-a", "Bearer token-b", "Bearer token-a"])
    }

    func testGeminiCLIDoesNotCacheEmptyLoadCodeAssistResponse() throws {
        let envKeys = ["GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT_ID"]
        var savedEnv: [String: String] = [:]
        for key in envKeys {
            if let value = ProcessInfo.processInfo.environment[key] {
                savedEnv[key] = value
                unsetenv(key)
            }
        }
        defer {
            for key in envKeys {
                if let value = savedEnv[key] { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }

        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let futureReset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3 * 3600))
        var loadReply = #"{"cloudaicompanionProject":"proj-stale","paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#
        var loadCalls = 0
        var quotaProjects: [String?] = []
        let missing = NSTemporaryDirectory() + "elink-missing-\(UUID().uuidString).json"
        let fetcher = UsageFetcher(
            claudeTokenProvider: { .failure(.claudeKeychainUnavailable) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            geminiCredentialsProvider: {
                .success(.init(accessToken: "valid-token", refreshToken: nil,
                               expiresAt: Date().addingTimeInterval(7200), quotaSubject: "sub-empty"))
            },
            antigravityStatuslinePath: missing,
            antigravityUsageProvider: { nil },
            pollTime: { now },
            requestHandler: { request in
                let url = request.url?.absoluteString ?? ""
                if url.hasSuffix(":loadCodeAssist") {
                    loadCalls += 1
                    return UsageFetcher.HTTPOutcome(data: Data(loadReply.utf8), status: 200, retryAfter: nil)
                }
                let body = request.httpBody
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                quotaProjects.append(body?["project"] as? String)
                let quota = """
                {"buckets":[{"modelId":"gemini-2.5-pro","remainingFraction":0.6,"resetTime":"\(futureReset)","window":"5h"}]}
                """
                return UsageFetcher.HTTPOutcome(data: Data(quota.utf8), status: 200, retryAfter: nil)
            }
        )

        // Seed cache with proj-stale.
        let seeded = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertEqual(seeded.plan, "Pro")
        XCTAssertEqual(quotaProjects, ["proj-stale"])
        XCTAssertEqual(loadCalls, 1)

        // After TTL expires, :loadCodeAssist returns empty {} -> clears stale cache and does NOT cache empty response.
        now = now.addingTimeInterval(3601)
        loadReply = "{}"
        let emptyResp = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertNil(emptyResp.plan)
        XCTAssertEqual(loadCalls, 2)
        XCTAssertEqual(quotaProjects.count, 2)
        XCTAssertNil(quotaProjects[1])

        // 60s later (well within TTL), fetcher must retry :loadCodeAssist instead of reusing cached empty response.
        now = now.addingTimeInterval(60)
        loadReply = #"{"cloudaicompanionProject":"proj-fresh","paidTier":{"id":"g1-ultra-tier","name":"Google AI Ultra"}}"#
        let recovered = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertEqual(recovered.plan, "Ultra")
        XCTAssertEqual(loadCalls, 3)
        XCTAssertEqual(quotaProjects.last ?? nil, "proj-fresh")
    }

    func testGeminiCLICacheDistinguishesEnvironmentProjectFromAutoDiscovery() throws {
        let envKeys = ["GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT_ID"]
        var savedEnv: [String: String] = [:]
        for key in envKeys {
            if let value = ProcessInfo.processInfo.environment[key] {
                savedEnv[key] = value
                unsetenv(key)
            }
        }
        defer {
            for key in envKeys {
                if let value = savedEnv[key] { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let futureReset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3 * 3600))
        var loadRequestedProjects: [String?] = []
        var quotaProjects: [String?] = []
        let missing = NSTemporaryDirectory() + "elink-missing-\(UUID().uuidString).json"
        let fetcher = UsageFetcher(
            claudeTokenProvider: { .failure(.claudeKeychainUnavailable) },
            codexCredentialsProvider: { .failure(.missingCodexFile) },
            geminiCredentialsProvider: {
                .success(.init(accessToken: "valid-token", refreshToken: nil,
                               expiresAt: Date().addingTimeInterval(7200), quotaSubject: "sub-env-switch"))
            },
            antigravityStatuslinePath: missing,
            antigravityUsageProvider: { nil },
            pollTime: { now },
            requestHandler: { request in
                let url = request.url?.absoluteString ?? ""
                let body = request.httpBody
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                if url.hasSuffix(":loadCodeAssist") {
                    let reqProject = body?["cloudaicompanionProject"] as? String
                    loadRequestedProjects.append(reqProject)
                    let json = reqProject == "prod"
                        ? #"{"cloudaicompanionProject":"prod","paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#
                        : #"{"cloudaicompanionProject":"default-proj","paidTier":{"id":"standard-tier","name":"Gemini Code Assist Standard"}}"#
                    return UsageFetcher.HTTPOutcome(data: Data(json.utf8), status: 200, retryAfter: nil)
                }
                quotaProjects.append(body?["project"] as? String)
                let quota = """
                {"buckets":[{"modelId":"gemini-2.5-pro","remainingFraction":0.6,"resetTime":"\(futureReset)","window":"5h"}]}
                """
                return UsageFetcher.HTTPOutcome(data: Data(quota.utf8), status: 200, retryAfter: nil)
            }
        )

        // 1. Explicit GOOGLE_CLOUD_PROJECT=prod
        setenv("GOOGLE_CLOUD_PROJECT", "prod", 1)
        let envUsage = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertEqual(envUsage.plan, "Pro")
        XCTAssertEqual(loadRequestedProjects, ["prod"])
        XCTAssertEqual(quotaProjects, ["prod"])

        // 2. Unset GOOGLE_CLOUD_PROJECT on same fetcher -> must re-discover default project via :loadCodeAssist.
        unsetenv("GOOGLE_CLOUD_PROJECT")
        let discovered = try XCTUnwrap(fetcher.fetchGeminiFromAPI(useEnvironment: true))
        XCTAssertEqual(discovered.plan, "Standard")
        XCTAssertEqual(loadRequestedProjects.count, 2)
        XCTAssertNil(loadRequestedProjects[1])
        XCTAssertEqual(quotaProjects, ["prod", "default-proj"])
    }
}
