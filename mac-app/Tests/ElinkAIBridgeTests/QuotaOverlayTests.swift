import XCTest
@testable import ElinkAIBridge

final class QuotaOverlayTests: XCTestCase {
    private let logs = AgentStatus(
        tokensToday: 123, primary: UsageWindow(percent: 98), weekly: UsageWindow(percent: 97),
        usageFetchedAt: Date().addingTimeInterval(-3600), usageCached: true
    )

    // A workspace alone cannot identify the user. A second poll simulates a rate limit.
    private func anonymousCodex(_ response: String?) -> UsageFetcher {
        var next = response
        return UsageFetcher(
            claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
            codexCredentialsProvider: { .success(("opaque-token", "shared-workspace")) },
            claudeRefresher: { _ in false },
            geminiCredentialsProvider: { nil },
            antigravityStatuslinePath: "/nonexistent/quota-overlay",
            antigravityUsageProvider: { nil },
            requestHandler: { request in
                guard request.url?.host == "chatgpt.com" else { return nil }
                defer { next = nil }
                return .init(data: Data((next ?? "{}").utf8),
                             status: next == nil ? 429 : 200, retryAfter: nil)
            }
        )
    }

    private func refresh(_ fetcher: UsageFetcher) -> AgentStatus {
        let done = expectation(description: "quota refresh")
        fetcher.refresh(force: true) { done.fulfill() }
        wait(for: [done], timeout: 5)
        let status = StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot(codex: logs)).codex
        XCTAssertNil(status.accounts)
        XCTAssertEqual(status.tokensToday, logs.tokensToday)
        return status
    }

    func testLiveAndCachedPartialQuotaNeverBorrowWeeklyWindowFromLogs() {
        let fetcher = anonymousCodex(#"{"rate_limit":{"primary_window":{"used_percent":35}}}"#)
        let live = refresh(fetcher)
        XCTAssertEqual(live.primary.percent, 35)
        XCTAssertNil(live.weekly.percent)
        XCTAssertNotNil(live.usageFetchedAt)
        XCTAssertEqual(live.usageFetchedAt, fetcher.codex.fetchedAt)
        XCTAssertFalse(live.usageCached)

        let cached = refresh(fetcher)
        XCTAssertEqual(cached.primary.percent, 35)
        XCTAssertNil(cached.weekly.percent)
        XCTAssertEqual(cached.usageFetchedAt, live.usageFetchedAt)
        XCTAssertTrue(cached.usageCached)
        XCTAssertTrue(cached.error?.contains("429") == true)
    }

    func testWeeklyOnlyAndPaidOrScopedOnlyObservationsReplaceLogQuota() {
        let responses = [
            #"{"rate_limit":{"secondary_window":{"used_percent":0}}}"#,
            #"{"rate_limit":{},"additional_rate_limits":[{"limit_name":"Spark","rate_limit":{"primary_window":{"used_percent":10}}}]}"#,
            #"{"rate_limit":{},"individual_limit":{"limit":100,"used":20}}"#,
            #"{"rate_limit":{},"credits":{"has_credits":true,"balance":"0"}}"#,
        ]
        for response in responses {
            let fetcher = anonymousCodex(response)
            let status = refresh(fetcher)
            let observed = fetcher.codex
            XCTAssertTrue(observed.hasWindows, response)
            XCTAssertNil(status.primary.percent, response)
            XCTAssertEqual(status.weekly, observed.weekly, response)
            XCTAssertEqual(status.scopedLimits, observed.scopedLimits, response)
            XCTAssertEqual(status.extraUsage, observed.extraUsage, response)
            XCTAssertEqual(status.creditBalance, observed.creditBalance, response)
            XCTAssertEqual(status.usageFetchedAt, observed.fetchedAt, response)
            XCTAssertFalse(status.usageCached, response)
        }
    }

    func testNoAnonymousObservationFallsBackToLogsWithOriginalTimestamp() {
        let status = refresh(anonymousCodex(nil))
        XCTAssertTrue(status.error?.contains("429") == true)
        var expected = logs
        expected.error = status.error
        XCTAssertEqual(status, expected)
    }
}
