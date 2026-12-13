import XCTest
@testable import ElinkAIBridge

final class PR66CombinedRegression: XCTestCase {
    func testRestartAndRateLimitDoNotMixWindowsOrMoveCacheToAnotherWorkspace() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UsageStore(path: root.appendingPathComponent("state.db").path)
        let jwt = "test." + Data(#"{"sub":"test-user"}"#.utf8).base64EncodedString() + ".signature"
        let reset = Int(Date().timeIntervalSince1970) + 3600

        func snapshot(workspace: String, status: Int, percent: Int? = nil) -> BridgeSnapshot {
            let fetcher = UsageFetcher(cacheStore: store,
                claudeCredentialProvider: { .failure(.invalidClaudeCredentials) },
                codexCredentialsProvider: { .success((jwt, workspace)) },
                geminiCredentialsProvider: { nil }, antigravityStatuslinePath: root.appendingPathComponent("not-present").path,
                antigravityUsageProvider: { nil }, requestHandler: { req in
                    guard req.url?.host == "chatgpt.com" else { return nil }
                    let json = percent.map {
                        "{\"rate_limit\":{\"primary_window\":{\"used_percent\":\($0),\"reset_at\":\(reset)}}}"
                    } ?? "{}"
                    return .init(data: Data(json.utf8), status: status, retryAfter: nil)
                })
            let finished = expectation(description: "quota fetched")
            fetcher.refresh(force: true) { finished.fulfill() }
            wait(for: [finished], timeout: 5)
            let oldLog = AgentStatus(weekly: UsageWindow(percent: 97),
                                      usageFetchedAt: Date().addingTimeInterval(-3600))
            return StatusService(usage: fetcher).applyingQuota(to: BridgeSnapshot(codex: oldLog))
        }

        let live = snapshot(workspace: "work-a", status: 200, percent: 57)
        XCTAssertEqual(live.codex.primary.percent, 57)
        XCTAssertNil(live.codex.weekly.percent)
        let same = snapshot(workspace: "work-a", status: 429)
        XCTAssertEqual(same.codex.primary.percent, 57)
        XCTAssertTrue(same.codex.usageCached)
        XCTAssertNil(same.codex.weekly.percent, "Old log cannot be attached to the recovered current-login observation")
        let different = snapshot(workspace: "work-b", status: 429)
        XCTAssertNotEqual(different.codex.accounts?.first?.id, same.codex.accounts?.first?.id)
        XCTAssertNil(different.codex.primary.percent, "Identical bearer token does not authorize reusing another workspace's quota")
    }
}
