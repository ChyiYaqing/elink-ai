import AppKit
import SwiftUI
import XCTest
@testable import ElinkAIBridge

final class PopOutRoutingTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults = preferences
        addTeardownBlock { preferences.removePersistentDomain(forName: suite) }
    }

    @MainActor
    func testHandoffKeepsPollingUntilLastWindowCloses() throws {
        var stops = 0
        let runtime = makeWindowRuntime(defaults: defaults, kiwiStop: { _ in stops += 1 })
        runtime.registerSurface(.popover)
        let timer = try XCTUnwrap(runtime.uiPollTimer)
        var events: [String] = []
        let router = WindowRouter(runtime: runtime, defaults: defaults, hooks: .init(
            applyActivationPolicy: { policy in
                if policy == .regular {
                    XCTAssertEqual(runtime.activeSurfaces.count, 2)
                    events.append("regular")
                }
            },
            activateApp: { XCTFail("不应激活应用") },
            closePopover: { popover in
                XCTAssertEqual(runtime.activeSurfaces.count, 2)
                popover.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
                XCTAssertTrue(timer.isValid)
                events.append("close")
            },
            presentMainWindow: { window in
                XCTAssertFalse(window.isVisible)
                XCTAssertTrue(runtime.activeSurfaces.contains(.popover))
                XCTAssertTrue(runtime.uiPollTimer === timer)
                events.append("show")
            }
        ))
        let main = router.popOut()
        XCTAssertEqual(events, ["regular", "show", "close"])
        XCTAssertEqual(runtime.activeSurfaces, [main.surfaceID])
        XCTAssertEqual(router.openRegularWindows, [main.surfaceID])
        XCTAssertEqual(stops, 0)
        XCTAssertTrue(runtime.uiPollTimer === timer)

        runtime.registerSurface(.popover)
        runtime.model.onOpenSettings?(.accounts)
        XCTAssertEqual(events, ["regular", "show", "close", "show", "close"])
        XCTAssertEqual(main.model.destination, .init(section: .settings, settingsSection: .accounts))
        XCTAssertEqual(runtime.activeSurfaces, [main.surfaceID])
        XCTAssertTrue(runtime.uiPollTimer === timer)
        XCTAssertEqual(stops, 0)
        main.window?.close()
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(timer.isValid)
    }

    @MainActor
    func testPlainPopOutPreservesActiveSection() {
        let runtime = makeWindowRuntime(defaults: defaults)
        let router = WindowRouter(runtime: runtime, defaults: defaults, hooks: .init(
            applyActivationPolicy: { _ in }, activateApp: {}, presentMainWindow: { _ in }
        ))
        let first = router.popOut(to: .init(section: .receipt))
        let reused = router.popOut()
        XCTAssertTrue(reused === first)
        XCTAssertEqual(reused.model.destination.section, .receipt)
        first.window?.close()
    }

    @MainActor
    func testPopOutRoutesReuseMainWindow() throws {
        let runtime = makeWindowRuntime(defaults: defaults)
        var quits = 0
        let router = WindowRouter(runtime: runtime, defaults: defaults, hooks: .init(
            applyActivationPolicy: { _ in }, activateApp: { XCTFail("不应激活应用") },
            terminateApp: { quits += 1 }, presentMainWindow: { XCTAssertFalse($0.isVisible) }
        ))
        let first = router.popOut()
        let destinations: [WorkspaceDestination] = [
            .init(section: .overview), .init(section: .usage, provider: "claude"),
            .init(section: .usage, provider: "codex"), .init(section: .usage, provider: "gemini"),
            .init(section: .sessions, sessionID: "live-child"), .init(section: .receipt),
            .init(section: .mesh), .init(section: .vps), .init(section: .screen),
            .init(section: .settings, settingsSection: .device),
        ]
        let popOut = try XCTUnwrap(runtime.model.onPopOut)
        for destination in destinations {
            popOut(destination)
            XCTAssertEqual(first.model.destination, destination)
            XCTAssertTrue(router.mainWindow === first)
        }
        XCTAssertEqual(router.settingsModel.section, .device)
        XCTAssertEqual(runtime.activeSurfaces, [first.surfaceID])
        first.window?.close()
        runtime.model.onQuitApp?()
        XCTAssertEqual(quits, 1)
    }

    private func session(_ id: String, _ time: TimeInterval, live: Bool = false) -> AgentSession {
        AgentSession(id: id, kind: .claude, title: id, snippet: "", model: "Claude",
                     lastModified: Date(timeIntervalSince1970: time), isLive: live)
    }

    func testCompactSessionsPrioritizeLiveChildrenAndFallBackToRecentRoots() {
        var parent = session("parent", 100)
        parent.children = [session("child", 6, live: true), session("old", 200)]
        let roots = [parent, session("one", 1, live: true), session("two", 2, live: true),
                     session("three", 3, live: true), session("recent", 300)]
        XCTAssertEqual(CompactPopoverView.compactSessions(from: roots).map(\.id), ["child", "three", "two"])
        XCTAssertEqual(CompactPopoverView.compactSessions(from: roots, limit: 1).first?.id, "child")
        XCTAssertTrue(CompactPopoverView.compactSessions(from: roots, limit: -1).isEmpty)
        parent.children.removeFirst()
        let inactive = [parent, session("latest", 400), session("older", 0), session("other", 101)]
        XCTAssertEqual(CompactPopoverView.compactSessions(from: inactive).map(\.id), ["latest", "parent", "other"])
    }

    func testOutputRateComesFromTheLatestLocalSessionOfThatProvider() {
        func rated(_ id: String, _ kind: AgentKind, _ time: TimeInterval, rate: Double?) -> AgentSession {
            var value = AgentSession(id: id, kind: kind, title: id, snippet: "", model: "m",
                                     lastModified: Date(timeIntervalSince1970: time))
            value.tokensPerSecond = rate
            return value
        }
        var parent = rated("parent", .claude, 10, rate: 40)
        parent.children = [rated("child", .claude, 20, rate: 60)]
        // 文件后来又被写过，但对话早就停了
        var touched = rated("touched", .claude, 500, rate: 5)
        touched.lastActivity = Date(timeIntervalSince1970: 1)
        var remote = rated("remote", .claude, 90, rate: 99)
        remote.remoteDevice = "Mac mini"
        let roots = [parent, touched, remote, rated("unknown", .claude, 80, rate: nil),
                     rated("codex", .codex, 70, rate: 30), rated("gemini", .gemini, 5, rate: 80),
                     rated("grok", .grok, 99, rate: nil)]
        func latest(_ key: String) -> String? { CompactPopoverView.latestRatedSession(providerKey: key, in: roots)?.id }
        XCTAssertEqual(latest("claude"), "child")
        XCTAssertEqual(latest("codex"), "codex")
        XCTAssertEqual(latest("gemini"), "gemini")
        XCTAssertNil(latest("grok"), "没有逐次用量，算不出来")
    }

    func testCompactSessionTitlePrefersSubagentNickname() {
        var child = session("subagent", 1, live: true)
        child.nickname = "Atlas"
        XCTAssertEqual(CompactPopoverView.sessionTitle(child), "Atlas")
        XCTAssertEqual(CompactPopoverView.sessionTitle(session("project", 1)), "project")
        XCTAssertEqual(CompactPopoverView.sessionTitle(session("", 1)), AgentKind.claude.rawValue)
    }

    func testCompactSessionsSortByActivityThenModificationTime() {
        var idle = session("idle", 300, live: true)
        idle.lastActivity = Date(timeIntervalSince1970: 100)
        let roots = [session("tie", 100, live: true), idle, session("active", 200, live: true)]
        XCTAssertEqual(CompactPopoverView.compactSessions(from: roots).map(\.id), ["active", "idle", "tie"])
    }

    @MainActor
    func testSessionDestinationsClearIncompatibleLiveFilterOnReusedView() throws {
        let model = PanelModel()
        model.agentSessionsEnabled = true
        var root = session("root", 1, live: true)
        root.children = [session("finished", 2), session("live", 3, live: true)]
        model.agentSessions = [root, session("old", 4)]
        let window = MainWindowModel(destination: .init(section: .sessions))
        let view = SessionsWorkspaceView(model: model, windowModel: window, history: .empty, theme: PanelTheme(.light),
                                         localID: "local", localName: "", nodes: [])
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        host.layoutSubtreeIfNeeded()
        let picker = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSegmentedControl }.first)
        let destinations: [WorkspaceDestination] = [
            .init(section: .sessions, sessionID: "live"),
            .init(section: .sessions, sessionID: "finished"),
            .init(section: .sessions, sessionID: "old", showAllSessions: true),
            .init(section: .sessions, showAllSessions: true),
            .init(section: .sessions, showAllSessions: true),
        ]
        for destination in destinations {
            picker.selectedSegment = 1
            picker.sendAction(picker.action, to: picker.target)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(picker.selectedSegment, 1)
            window.navigate(to: destination)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(picker.selectedSegment, destination.sessionID == "live" ? 1 : 0)
        }
    }

    func testVpsHealthDistinguishesStalePendingAndFailedReadings() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let response = KiwiVMMonitor.HTTPResult(data: Data(#"{"plan":"test","ve_status":"running"}"#.utf8), status: 200)
        let server = try KiwiVMMonitor.parse(response, credential: .init(veid: "1", label: "", apiKey: ""), now: now).get()
        let fresh = CompactPopoverView.vpsHealth(servers: [server], failures: [:], updatedAt: now, now: now)
        XCTAssertTrue(fresh.healthy)
        XCTAssertEqual(fresh.value, "1/1")
        let partial = CompactPopoverView.vpsHealth(configuredVeids: ["1", "2"], servers: [server],
                                                   failures: [:], updatedAt: now, now: now)
        XCTAssertFalse(partial.healthy)
        XCTAssertEqual(partial.value, "1/2 · " + tr("更新中", "updating"))
        let mixed = CompactPopoverView.vpsHealth(configuredVeids: ["1", "2"], servers: [server],
                                                 failures: ["2": .unreachable], updatedAt: now, now: now)
        XCTAssertFalse(mixed.healthy)
        XCTAssertEqual(mixed.value, "1/2 · " + tr("失败", "err"))
        let old = now.addingTimeInterval(-3600)
        var cached = server
        cached.veid = "2"
        cached.fetchedAt = old
        let stale = CompactPopoverView.vpsHealth(servers: [server, cached], failures: [:], updatedAt: now, now: now)
        XCTAssertFalse(stale.healthy)
        XCTAssertEqual(stale.value, "2/2 · " + tr("旧", "stale"))
        XCTAssertEqual(stale.tooltip, VpsCard.subtitle(total: 2, running: 2, updatedAt: old, now: now))
        for snapshot in [server, cached] {
            let error = CompactPopoverView.vpsHealth(servers: [snapshot], failures: [snapshot.veid: .unreachable],
                                                     updatedAt: now, now: now)
            XCTAssertFalse(error.healthy)
            XCTAssertEqual(error.value, "1/1 · " + tr("失败", "err"))
            XCTAssertEqual(error.tooltip, tr("部分或全部服务器读取失败 · ", "One or more server reads failed · ")
                + VpsCard.subtitle(total: 1, running: 1, updatedAt: snapshot.fetchedAt, now: now))
        }
        let pending = CompactPopoverView.vpsHealth(configuredVeids: ["2"], servers: [server],
                                                   failures: ["1": .unreachable], updatedAt: nil, now: now)
        XCTAssertFalse(pending.healthy)
        XCTAssertEqual(pending.value, tr("更新中", "Updating"))
        let failed = CompactPopoverView.vpsHealth(servers: [], failures: ["1": .unreachable], updatedAt: now, now: now)
        XCTAssertFalse(failed.healthy)
        XCTAssertEqual(failed.value, tr("读取失败", "Failed"))
    }

    func testMeshHealthRequiresConfigurationICMPAndHosts() {
        let now = Date(timeIntervalSince1970: 10_000)
        let host = MeshHostView(name: "test", overlay: "10.0.0.1", state: .online)
        let unset = CompactPopoverView.meshHealth(configured: false, icmpAvailable: true,
                                                  lighthouseReachable: true, hosts: [], updatedAt: nil)
        XCTAssertFalse(unset.healthy)
        XCTAssertEqual(unset.value, tr("未配置", "Not set"))
        let unavailable = CompactPopoverView.meshHealth(configured: true, icmpAvailable: false,
                                                        lighthouseReachable: true, hosts: [host], updatedAt: nil)
        XCTAssertFalse(unavailable.healthy)
        XCTAssertEqual(unavailable.value, tr("不可测", "No ICMP"))
        let pending = CompactPopoverView.meshHealth(configured: true, icmpAvailable: true,
                                                    lighthouseReachable: false, hosts: [], updatedAt: nil)
        XCTAssertFalse(pending.healthy)
        XCTAssertEqual(pending.value, tr("等待读取", "Pending"))
        for reachable in [true, false] {
            let empty = CompactPopoverView.meshHealth(configured: true, icmpAvailable: true,
                                                      lighthouseReachable: reachable, hosts: [], updatedAt: now)
            XCTAssertFalse(empty.healthy)
            XCTAssertEqual(empty.value, reachable ? tr("暂无节点", "No hosts") : tr("读取失败", "Failed"))
            XCTAssertEqual(empty.tooltip, reachable
                ? tr("Lighthouse 名册为空", "Lighthouse roster is empty")
                : tr("无法读取 Lighthouse 节点名册", "Failed to fetch Lighthouse roster"))
            let populated = CompactPopoverView.meshHealth(configured: true, icmpAvailable: true,
                                                          lighthouseReachable: reachable, hosts: [host],
                                                          updatedAt: now, now: now)
            XCTAssertEqual(populated.healthy, reachable)
            XCTAssertEqual(populated.value, reachable ? "1/1" : "1/1 · " + tr("失联", "err"))
            let old = now.addingTimeInterval(-121)
            let stale = CompactPopoverView.meshHealth(configured: true, icmpAvailable: true,
                                                      lighthouseReachable: reachable, hosts: [host],
                                                      updatedAt: old, now: now)
            XCTAssertFalse(stale.healthy)
            XCTAssertEqual(stale.value, "1/1 · " + tr("旧", "stale"))
            XCTAssertEqual(stale.tooltip, UsagePanelView.meshSubtitle(total: 1, reachable: 1, updatedAt: old, now: now))
        }
    }

    @MainActor
    func testDeviceStripShowsReportedErrorAndPrioritizesActionError() throws {
        let runtime = makeWindowRuntime(defaults: defaults)
        runtime.model.deviceConnectionEnabled = true
        let view = CompactPopoverView(model: runtime.model, operations: runtime.operations, cluster: runtime.cluster, mesh: runtime.mesh, kiwi: runtime.kiwi)
        func height() -> CGFloat {
            NSHostingController(rootView: view.deviceStrip(PanelTheme(.light)))
                .sizeThatFits(in: NSSize(width: 400, height: 300)).height
        }
        let normal = height()
        let info = try DeviceInfo(json: ["device_type": "elink-agent", "stale": false,
                                         "error": "Render failed\nDisplay busy"])
        runtime.applyDeviceInfo(.success(info))
        let reported = height()
        XCTAssertGreaterThan(reported, normal)
        runtime.operations.fail(.deviceAction, message: "HTTP 500")
        let action = height()
        XCTAssertGreaterThan(action, normal)
        runtime.model.deviceReportedError = nil
        XCTAssertEqual(height(), action)
        runtime.model.deviceReportedError = "Render failed\nDisplay busy"
        runtime.operations.dismiss(.deviceAction)
        XCTAssertEqual(height(), reported)
    }

    @MainActor
    func testQuotaHeadingDistinguishesConfirmedUnknownAndLocalAccounts() {
        let local = "local@example.com"
        let usage = ProviderUsage(primary: .init(percent: 20))
        let verified = QuotaAccount(id: "a", label: "Work", usage: usage, email: "work@example.com")
        let known = CompactPopoverView.quotaIdentity(AgentStatus(accounts: [verified]), localEmail: local)
        XCTAssertEqual(known.heading, verified.displayName)

        let unknown = QuotaAccount(id: "b", label: "Mac", usage: usage, unidentified: true)
        let unconfirmed = CompactPopoverView.quotaIdentity(AgentStatus(accounts: [unknown]), localEmail: local)
        XCTAssertEqual(unconfirmed.heading, tr("账号未识别 · Mac", "Account unknown · Mac"))

        let anonymous = CompactPopoverView.quotaIdentity(AgentStatus(primary: usage.primary), localEmail: local)
        XCTAssertEqual(anonymous.heading, tr("额度归属未确认", "Quota owner unknown"))
        XCTAssertEqual(anonymous.loginNote, tr("本机登录：\(local)", "Local login: \(local)"))
        XCTAssertNil(CompactPopoverView.quotaIdentity(AgentStatus(accounts: []), localEmail: local).heading)
    }

    @MainActor
    func testAccountSummaryReportsErrorsCachedAgeAndEmptyHealthyState() {
        let now = Date(timeIntervalSince1970: 10_000)
        let healthy = CompactPopoverView.summary(AgentStatus(weekly: .init(percent: 50)), now: now)
        XCTAssertFalse(healthy.warning)
        XCTAssertTrue(healthy.text.isEmpty)

        let failed = AgentStatus(weekly: .init(percent: 51), error: "HTTP 500")
        let failedSummary = CompactPopoverView.summary(failed, now: now)
        XCTAssertTrue(failedSummary.warning)
        XCTAssertTrue(failedSummary.text.contains(tr("更新失败", "Update failed")))
        XCTAssertTrue(failedSummary.text.contains("HTTP 500"))

        let cached = AgentStatus(weekly: .init(percent: 95), usageFetchedAt: now.addingTimeInterval(-7200), usageCached: true)
        let cachedSummary = CompactPopoverView.summary(cached, now: now)
        let age = tr("缓存 · 2小时前", "Cached · 2h ago")
        XCTAssertTrue(cachedSummary.warning)
        XCTAssertEqual(cachedSummary.text, age)
        XCTAssertEqual(cachedSummary.tooltip, age)
    }

    @MainActor
    func testAccountSummaryRateLimitShowsExceededQuotaAndReset() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let status = AgentStatus(weekly: .init(percent: 100, resetMinutes: 30), error: "HTTP 429")
        let summary = CompactPopoverView.summary(status, now: now)
        let notice = try XCTUnwrap(UsagePresentation.notice(status, now: now))
        XCTAssertTrue(summary.warning)
        XCTAssertEqual(summary.text, notice.text)
        XCTAssertFalse(summary.tooltip.contains(tr("更新失败", "Update failed")))
        XCTAssertFalse(summary.tooltip.contains("HTTP 429"))
    }

    @MainActor
    func testAccountSummaryCachedRateLimitSuppressesNoticeOnlyWhileFresh() {
        let now = Date(timeIntervalSince1970: 10_000)
        for minutes in [5, 20] {
            let status = AgentStatus(weekly: .init(percent: 30), error: "HTTP 429",
                                     usageFetchedAt: now.addingTimeInterval(-Double(minutes * 60)), usageCached: true)
            let summary = CompactPopoverView.summary(status, now: now)
            XCTAssertTrue(summary.warning)
            XCTAssertTrue(summary.text.contains(tr("缓存", "Cached")))
            XCTAssertEqual(summary.text.contains(tr("用量更新受限", "Usage updates limited")), minutes == 20)
            XCTAssertFalse(summary.tooltip.contains(tr("更新失败", "Update failed")))
            XCTAssertFalse(summary.tooltip.contains("HTTP 429"))
        }
    }

    @MainActor
    func testDuplicateQuotaNamesUseDistinctSuffixesInAccountLabels() {
        let first = QuotaAccount(id: "auto-abc123", label: "Work", usage: ProviderUsage())
        let second = QuotaAccount(id: "auto-def456", label: "Work", usage: ProviderUsage())
        let accounts = [first, second]
        let identity = CompactPopoverView.quotaIdentity(AgentStatus(accounts: accounts), localEmail: nil)
        XCTAssertEqual(identity.heading, "Work · ABC123")
        XCTAssertEqual(CompactPopoverView.accountLabel(first, among: accounts), "Work · ABC123")
        XCTAssertEqual(CompactPopoverView.accountLabel(second, among: accounts), "Work · DEF456")
    }

    @MainActor
    func testDuplicateQuotaNamesWithMatchingSuffixUseFullIDs() {
        let work = QuotaAccount(id: "work-claude", label: "Claude", usage: ProviderUsage())
        let home = QuotaAccount(id: "home-claude", label: "Claude", usage: ProviderUsage())
        for (first, second) in [(work, home), (home, work)] {
            let accounts = [first, second]
            XCTAssertEqual(UsagePresentation.QuotaOwner(first, among: accounts).headingSuffix, first.id)
            let identity = CompactPopoverView.quotaIdentity(AgentStatus(accounts: accounts), localEmail: nil)
            XCTAssertEqual(identity.heading, "Claude · \(first.id)")
            XCTAssertEqual(CompactPopoverView.accountLabel(second, among: accounts), "Claude · \(second.id)")
        }
    }

    @MainActor
    func testCachedQuotaWarnsWithActualAgeEvenWithoutNotice() throws {
        let now = Date()
        for (minutes, error) in [(20, nil), (5, "HTTP 429"), (20, "HTTP 429")] {
            let status = AgentStatus(primary: .init(percent: 30), error: error,
                                     usageFetchedAt: now.addingTimeInterval(-Double(minutes * 60)), usageCached: true)
            if error == nil || minutes < 10 { XCTAssertNil(UsagePresentation.notice(status, now: now)) }
            let summary = CompactPopoverView.summary(status, now: now)
            let freshness = try XCTUnwrap(UsagePresentation.freshnessText(status, now: now))
            XCTAssertTrue(summary.text.hasPrefix(freshness))
            XCTAssertTrue(summary.warning)
        }
    }

    @MainActor
    func testExtraUsageAndCreditBalanceEachRenderWithoutRegularWindows() {
        let runtime = makeWindowRuntime(defaults: defaults)
        let view = CompactPopoverView(model: runtime.model, operations: runtime.operations, cluster: runtime.cluster,
                                      mesh: runtime.mesh, kiwi: runtime.kiwi)
        func height(_ usage: ProviderUsage) -> CGFloat {
            // 保留额外账号摘要，避免空状态文本与指标行高度相抵。
            runtime.model.claude.accounts = [
                QuotaAccount(id: "a", label: "Primary", usage: usage),
                QuotaAccount(id: "b", label: "Other", usage: ProviderUsage())
            ]
            return NSHostingController(rootView: view.providers(PanelTheme(.light)))
                .sizeThatFits(in: NSSize(width: 372, height: 700)).height
        }
        let empty = height(ProviderUsage())
        let extra = ExtraUsage(used: 3, limit: 12, percent: 25, unit: "EUR")
        XCTAssertGreaterThan(height(ProviderUsage(extraUsage: extra)), empty)
        XCTAssertGreaterThan(height(ProviderUsage(creditBalance: 0)), empty)
    }

    @MainActor
    func testAdditionalAccountsAndErrorsShareOneSummaryLine() {
        let runtime = makeWindowRuntime(defaults: defaults)
        let model = runtime.model
        let view = CompactPopoverView(model: model, operations: runtime.operations, cluster: runtime.cluster,
                                      mesh: runtime.mesh, kiwi: runtime.kiwi)
        func height(_ accounts: [QuotaAccount]) -> CGFloat {
            model.claude.accounts = accounts
            return NSHostingController(rootView: view.providers(PanelTheme(.light)))
                .sizeThatFits(in: NSSize(width: 372, height: 700)).height
        }
        let first = QuotaAccount(id: "a", label: "Primary", usage: ProviderUsage(weekly: .init(percent: 75)))
        let second = QuotaAccount(id: "b", label: "Work", usage: ProviderUsage(primary: .init(percent: 20)))
        let shortFailed = QuotaAccount(id: "c", label: "Other", usage: ProviderUsage(error: "HTTP 500"))
        let longFailed = QuotaAccount(id: "c", label: "Other", usage: ProviderUsage(error: String(repeating: "Error ", count: 60)))
        let single = height([first])
        let two = height([first, second])
        let threeShort = height([first, second, shortFailed])
        let threeLong = height([first, second, longFailed])
        XCTAssertGreaterThan(two, single)
        XCTAssertGreaterThan(threeShort, two)
        XCTAssertEqual(threeLong, threeShort, accuracy: 1)
    }

    @MainActor
    func testOffscreenWidthsAndDeviceControls() throws {
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }
        let runtime = makeWindowRuntime(defaults: defaults)
        let kiwi = KiwiVMMonitor(credentials: [.init(veid: "1", label: "Test", apiKey: "")], requestHandler: { _ in nil })
        let model = runtime.model
        model.agentSessionsEnabled = true
        model.agentSessions = [session("Process usage history", Date().timeIntervalSince1970, live: true)]
        model.claude.needsInput = true
        model.claude.primary.percent = 100
        model.claude.weekly = UsageWindow(percent: 99, resetMinutes: 10_020)
        model.claude.scopedLimits = [ScopedLimit(id: "opus", title: "Claude/GPT 7d", window: model.claude.weekly)]
        model.claude.extraUsage = ExtraUsage(used: 123.76, limit: 200.0, percent: 62, unit: "USD")
        model.codex = model.claude
        model.claude.accounts = [
            QuotaAccount(id: "primary", label: "a.long.account.name@example.com", usage: model.claude.quota),
            QuotaAccount(id: "other", label: "Other", usage: ProviderUsage(error: "HTTP 500"))
        ]
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            model.language = language
            model.updatedText = AppRuntime.updatedText(nil)
            model.deviceBadge = tr("连接中", "Connecting")
            for gemini in [false, true] {
                model.gemini = gemini ? model.claude : AgentStatus()
                let width: CGFloat = 372
                for enabled in [false, true] {
                    model.deviceConnectionEnabled = enabled
                    let view = CompactPopoverView(model: model, operations: runtime.operations, cluster: runtime.cluster, mesh: runtime.mesh, kiwi: kiwi)
                    let host = NSHostingView(rootView: view)
                    let size = host.fittingSize
                    XCTAssertEqual(size.width, width)
                    XCTAssertGreaterThan(size.height, 180)
                    XCTAssertLessThanOrEqual(size.height, model.panelMaxHeight)
                    host.frame = NSRect(origin: .zero, size: size)
                    host.layoutSubtreeIfNeeded()
                    let scroll = try XCTUnwrap(host.descendants.compactMap { $0 as? NSScrollView }.first)
                    let document = try XCTUnwrap(scroll.documentView)
                    XCTAssertLessThanOrEqual(document.frame.width, scroll.contentSize.width)
                    let row = NSHostingController(rootView: view.providers(PanelTheme(.light)))
                    let available = scroll.contentSize.width
                    let required = row.sizeThatFits(in: NSSize(width: available, height: 700))
                    XCTAssertLessThanOrEqual(required.width, available)
                    // 长账号、状态与三位百分比不应让紧凑行换行。
                    let wide = row.sizeThatFits(in: NSSize(width: 900, height: 700))
                    XCTAssertEqual(required.height, wide.height, accuracy: 1)
                    let pickers = host.descendants.compactMap { $0 as? NSSegmentedControl }
                    XCTAssertEqual(pickers.map(\.segmentCount), enabled ? [4] : [])
                    for control in host.descendants where control is NSControl || control is NSScrollView {
                        let frame = host.convert(control.bounds, from: control)
                        XCTAssertGreaterThanOrEqual(frame.minX, 0)
                        XCTAssertLessThanOrEqual(frame.maxX, width)
                    }
                }
            }
        }
    }

    @MainActor
    func testUniformAccountBlocksAlignHeadingsAndRenderWeeklyPaceTicks() throws {
        let runtime = makeWindowRuntime(defaults: defaults)
        let claudeFirst = QuotaAccount(
            id: "claude-1",
            label: "Personal",
            usage: ProviderUsage(primary: .init(percent: 0, resetMinutes: 120), weekly: .init(percent: 30, resetMinutes: 5_040)),
            email: "personal@example.test"
        )
        let claudeSecond = QuotaAccount(
            id: "claude-2",
            label: "Team",
            usage: ProviderUsage(primary: .init(percent: 40, resetMinutes: 60), weekly: .init(percent: 60, resetMinutes: 2_520)),
            email: "team@example.test"
        )
        let firstID = "auto-111111"
        let secondID = "auto-222222"
        let firstAccount = QuotaAccount(
            id: firstID,
            label: QuotaIdentity.automaticLabel(firstID, product: "Antigravity"),
            usage: ProviderUsage(weekly: UsageWindow(percent: 25, resetMinutes: 5_040)),
            email: "first@example.test"
        )
        let secondAccount = QuotaAccount(
            id: secondID,
            label: QuotaIdentity.automaticLabel(secondID, product: "Antigravity"),
            usage: ProviderUsage(weekly: UsageWindow(percent: 40, resetMinutes: 2_520)),
            email: "second@example.test"
        )
        runtime.model.claude.accounts = [claudeFirst, claudeSecond]
        runtime.model.gemini.accounts = [firstAccount, secondAccount]

        XCTAssertEqual(CompactPopoverView.quotaIdentity(runtime.model.gemini, localEmail: nil).heading, "first@example.test")
        XCTAssertEqual(CompactPopoverView.accountLabel(secondAccount, among: [firstAccount, secondAccount]), "second@example.test")
        let secondOwner = UsagePresentation.QuotaOwner(secondAccount, among: [firstAccount, secondAccount])
        XCTAssertNil(secondOwner.identityCaption)
        XCTAssertEqual(secondOwner.heading, "second@example.test")

        let width: CGFloat = 372
        let view = CompactPopoverView(model: runtime.model, operations: runtime.operations,
                                      cluster: runtime.cluster, mesh: runtime.mesh, kiwi: runtime.kiwi)
        let host = NSHostingView(rootView: view.providers(PanelTheme(.light)).frame(width: width))
        let size = NSSize(width: width, height: max(host.fittingSize.height, 260))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()

        let sublayers = try XCTUnwrap(host.layer?.sublayers)
        let dividers = sublayers
            .filter { $0.frame.height <= 1.5 && $0.frame.width >= width - 4 }
            .sorted { $0.frame.minY < $1.frame.minY }
        guard dividers.count == 4 else {
            XCTFail("Expected 4 full-width dividers between 5 uniform account blocks, got \(dividers.count)")
            return
        }

        func headingFrame(minY: CGFloat, maxY: CGFloat, label: String) throws -> CGRect {
            let blockLayers = sublayers
                .filter { $0.frame.minY >= minY && $0.frame.maxY <= maxY && $0.frame.height >= 10 }
                .map(\.frame)
            let pet = try XCTUnwrap(
                blockLayers.first { abs($0.minX - 16) <= 1 && abs($0.width - 18) <= 1 && abs($0.height - 13) <= 1 },
                "Missing pet icon in block \(label) (layers: \(blockLayers))"
            )
            let headerRow = blockLayers
                .filter { abs($0.midY - pet.midY) <= 4 && $0.minX > pet.maxX + 20 && $0.width >= 40 }
                .sorted { $0.minX < $1.minX }
            return try XCTUnwrap(
                headerRow.last,
                "Missing heading layer in block \(label) (layers: \(blockLayers))"
            )
        }

        let claudeFirstFrame = try headingFrame(minY: 0, maxY: dividers[0].frame.minY, label: "Claude #1")
        let claudeSecondFrame = try headingFrame(minY: dividers[0].frame.maxY, maxY: dividers[1].frame.minY, label: "Claude #2")
        XCTAssertEqual(claudeFirstFrame.minX, claudeSecondFrame.minX, accuracy: 2,
                       "Claude account headings should align on the same leading column")

        let firstFrame = try headingFrame(minY: dividers[2].frame.maxY, maxY: dividers[3].frame.minY, label: "Gemini #1")
        let secondFrame = try headingFrame(minY: dividers[3].frame.maxY, maxY: size.height, label: "Gemini #2")
        XCTAssertEqual(secondFrame.minX, firstFrame.minX, accuracy: 2,
                       "Secondary Gemini heading should share leading column with primary heading (first: \(firstFrame), second: \(secondFrame))")

        let firstTick = try XCTUnwrap(
            sublayers.first {
                $0.frame.minY > dividers[2].frame.maxY && $0.frame.maxY < dividers[3].frame.minY
                    && abs($0.frame.width - 2.5) <= 0.5 && abs($0.frame.height - 11) <= 0.5
            }?.frame,
            "Missing weekly pace tick in Gemini #1"
        )
        let secondTick = try XCTUnwrap(
            sublayers.first {
                $0.frame.minY > dividers[3].frame.maxY
                    && abs($0.frame.width - 2.5) <= 0.5 && abs($0.frame.height - 11) <= 0.5
            }?.frame,
            "Missing weekly pace tick in Gemini #2"
        )
        XCTAssertGreaterThan(secondTick.minX, firstTick.minX,
                             "75% elapsed pace tick should render further right than 50% elapsed pace tick")
    }

    func testWeeklyPaceFractionTooltipAndHeaderSubtitleHelpers() throws {
        XCTAssertNil(CompactPopoverView.weeklyPaceFraction(resetMinutes: nil))
        XCTAssertNil(CompactPopoverView.weeklyPaceFraction(resetMinutes: 0))
        XCTAssertNil(CompactPopoverView.weeklyPaceFraction(resetMinutes: -60))
        XCTAssertNil(CompactPopoverView.weeklyPaceFraction(resetMinutes: 10_080))
        XCTAssertNil(CompactPopoverView.weeklyPaceFraction(resetMinutes: 12_000))
        XCTAssertEqual(try XCTUnwrap(CompactPopoverView.weeklyPaceFraction(resetMinutes: 5_040)), 0.5, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(CompactPopoverView.weeklyPaceFraction(resetMinutes: 2_520)), 0.75, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(CompactPopoverView.weeklyPaceFraction(resetMinutes: 7_560)), 0.25, accuracy: 0.0001)

        let tooltipWithReset = CompactPopoverView.metricTooltip(percent: 42.6, resetMinutes: 120)
        XCTAssertTrue(tooltipWithReset.contains("43%"))
        XCTAssertTrue(tooltipWithReset.contains(UsagePresentation.quotaResetText(120)))

        let tooltipWithoutReset = CompactPopoverView.metricTooltip(percent: 0, resetMinutes: nil)
        XCTAssertTrue(tooltipWithoutReset.contains("0%"))
        XCTAssertTrue(tooltipWithoutReset.contains(UsagePresentation.quotaResetText(nil)))

        // The weekly tick is explained only where it is drawn.
        XCTAssertFalse(tooltipWithReset.contains("\n"))
        for (percent, verdict) in [
            (76.0, tr("用量偏快", "usage is ahead of pace")),
            (22.0, tr("用量与时间同步", "usage is on pace")),
            (10.0, tr("用量偏慢", "usage is behind pace")),
        ] {
            let expected = tr("竖线：7 天已过 20%，\(verdict)", "Tick: 20% of the 7 days elapsed, \(verdict)")
            let tooltip = CompactPopoverView.metricTooltip(percent: percent, resetMinutes: 8_064, paceFraction: 0.2)
            XCTAssertEqual(tooltip.components(separatedBy: "\n").last, expected)
            XCTAssertTrue(CompactPopoverView.metricAccessibilityLabel(
                label: "7d", percent: percent, resetMinutes: 8_064, paceFraction: 0.2).contains(expected))
        }

        let fallback = "Updated 1m ago"
        XCTAssertEqual(CompactPopoverView.headerSubtitle(totalTokens: 0, updatedText: fallback), fallback)
        XCTAssertEqual(CompactPopoverView.headerSubtitle(totalTokens: -10, updatedText: fallback), fallback)
        let activeSubtitle = CompactPopoverView.headerSubtitle(totalTokens: 1_500_000, updatedText: fallback)
        XCTAssertTrue(activeSubtitle.contains("1.5M"))
        XCTAssertTrue(activeSubtitle.contains("tokens"))
    }

    func testTotalTokensTodayPreservesUncategorizedAndHigherCloudTotals() {
        let uncategorizedToday = (
            AgentStatus(tokensToday: 2_050),
            CostSummary(todayTokens: 0, monthTokens: 5_000) as CostSummary?
        )
        XCTAssertEqual(CompactPopoverView.totalTokensToday(entries: [uncategorizedToday]), 2_050)

        let partialToday = (
            AgentStatus(tokensToday: 2_050),
            CostSummary(todayTokens: 800, monthTokens: 5_000) as CostSummary?
        )
        XCTAssertEqual(CompactPopoverView.totalTokensToday(entries: [partialToday]), 2_050)

        let higherCloud = (
            AgentStatus(tokensToday: 1_000),
            CostSummary(todayTokens: 3_000, monthTokens: 8_000) as CostSummary?
        )
        XCTAssertEqual(CompactPopoverView.totalTokensToday(entries: [higherCloud]), 3_000)

        let negative = (
            AgentStatus(tokensToday: -100),
            CostSummary(todayTokens: -50, monthTokens: 100) as CostSummary?
        )
        XCTAssertEqual(
            CompactPopoverView.totalTokensToday(entries: [uncategorizedToday, higherCloud, negative]),
            5_050
        )
    }

    @MainActor
    func testRenderedAccessibilityLabelsExposePercentagesAndExtraUsageCents() throws {
        let runtime = makeWindowRuntime(defaults: defaults)
        let extra = ExtraUsage(used: 123.76, limit: 200.0, percent: 62, unit: "USD")
        runtime.model.claude = AgentStatus(
            primary: .init(percent: 27, resetMinutes: 193),
            weekly: .init(percent: 45, resetMinutes: 5_040),
            extraUsage: extra
        )
        let metricLabel = CompactPopoverView.metricAccessibilityLabel(label: "5h", percent: 27, resetMinutes: 193)
        let weeklyLabel = CompactPopoverView.metricAccessibilityLabel(label: "7d", percent: 45, resetMinutes: 5_040)
        XCTAssertTrue(metricLabel.contains("5h"))
        XCTAssertTrue(metricLabel.contains("27%"))
        let extraLabel = CompactPopoverView.extraUsageAccessibilityLabel(extra)
        XCTAssertTrue(extraLabel.contains("62%"))
        XCTAssertTrue(extraLabel.contains("$123.76"))
        XCTAssertTrue(extraLabel.contains("$200.00"))
        XCTAssertFalse(extraLabel.contains("$124"))

        let enhancedAttr = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previousEnhanced = NSApplication.shared.accessibilityAttributeValue(enhancedAttr)
        NSApplication.shared.accessibilitySetValue(kCFBooleanTrue, forAttribute: enhancedAttr)
        defer {
            NSApplication.shared.accessibilitySetValue(previousEnhanced ?? kCFBooleanFalse, forAttribute: enhancedAttr)
        }
        let view = CompactPopoverView(model: runtime.model, operations: runtime.operations,
                                      cluster: runtime.cluster, mesh: runtime.mesh, kiwi: runtime.kiwi)
        let width: CGFloat = 372
        let host = NSHostingView(rootView: view.providers(PanelTheme(.light)).frame(width: width))
        let size = NSSize(width: width, height: max(host.fittingSize.height, 260))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        var labels: [String] = []
        var visited = Set<ObjectIdentifier>()
        func stringValue(_ obj: NSObject, _ selector: Selector) -> String? {
            guard obj.responds(to: selector) else { return nil }
            return obj.perform(selector)?.takeUnretainedValue() as? String
        }
        func collect(_ element: AnyObject) {
            let id = ObjectIdentifier(element)
            guard visited.insert(id).inserted else { return }
            if let obj = element as? NSObject {
                for sel in [
                    #selector(NSAccessibilityProtocol.accessibilityLabel),
                    #selector(NSAccessibilityProtocol.accessibilityTitle),
                    #selector(NSAccessibilityProtocol.accessibilityValue),
                ] {
                    if let text = stringValue(obj, sel), !text.isEmpty { labels.append(text) }
                }
                let childrenSel = #selector(NSAccessibilityProtocol.accessibilityChildren)
                if obj.responds(to: childrenSel),
                   let children = obj.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children { collect(child as AnyObject) }
                }
            }
            if let view = element as? NSView {
                for subview in view.subviews { collect(subview) }
            }
        }
        collect(host)
        let combined = labels.joined(separator: "\n")
        XCTAssertTrue(combined.contains(metricLabel), "Expected \(metricLabel) in accessibility tree: \(combined)")
        XCTAssertTrue(combined.contains(weeklyLabel), "Expected \(weeklyLabel) in accessibility tree: \(combined)")
        XCTAssertTrue(combined.contains(extraLabel), "Expected \(extraLabel) in accessibility tree: \(combined)")
        XCTAssertFalse(combined.contains("$124"), "Unexpected rounded $124 in accessibility tree: \(combined)")
    }

    @MainActor
    func testWeeklyScopedLimitsRenderPaceTickAndExcludeNonWeeklyLimits() throws {
        let weeklyLimits = [
            ScopedLimit(id: "3p-weekly", title: "Claude/GPT 7 天", window: .init(percent: 40, resetMinutes: 2_520)),
            ScopedLimit(id: "3p-weekly", title: "Claude/GPT 7d", window: .init(percent: 40, resetMinutes: 2_520)),
            ScopedLimit(id: "seven_day_opus", title: "Opus", window: .init(percent: 40)),
            ScopedLimit(id: "seven_day_sonnet", title: "Sonnet", window: .init(percent: 40)),
            ScopedLimit(id: "codex-spark", title: "Codex Spark 周", window: .init(percent: 40)),
            ScopedLimit(id: "codex-spark", title: "Codex Spark weekly", window: .init(percent: 40)),
            ScopedLimit(id: "pro:w", title: "Pro", window: .init(percent: 40)),
            ScopedLimit(id: "custom", title: "Model 7天", window: .init(percent: 40)),
        ]
        for limit in weeklyLimits {
            XCTAssertTrue(CompactPopoverView.isWeeklyScopedLimit(limit, providerKey: "gemini"),
                          "Expected weekly match for \(limit.id) / \(limit.title)")
        }

        let nonWeeklyLimits = [
            ScopedLimit(id: "3p-5h", title: "Claude/GPT 5 小时", window: .init(percent: 40, resetMinutes: 120)),
            ScopedLimit(id: "3p-5h", title: "Claude/GPT 5h", window: .init(percent: 40, resetMinutes: 120)),
            ScopedLimit(id: "gemini-pro:p", title: "Gemini Pro", window: .init(percent: 40)),
            ScopedLimit(id: "codex-spark", title: "Codex Spark", window: .init(percent: 40)),
        ]
        for limit in nonWeeklyLimits {
            XCTAssertFalse(CompactPopoverView.isWeeklyScopedLimit(limit, providerKey: "gemini"),
                           "Expected non-weekly for \(limit.id) / \(limit.title)")
        }

        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let resetISO = ISO8601DateFormatter().string(from: now.addingTimeInterval(42 * 3600))
        let claudePayload: [String: Any] = [
            "limits": [
                [
                    "group": "weekly",
                    "percent": 40,
                    "resets_at": resetISO,
                    "scope": ["model": ["id": "claude-opus-5", "display_name": "Opus"]],
                ]
            ]
        ]
        let parsedClaude = UsageFetcher.claudeScopedLimits(claudePayload, now: now)
        let opusLimit = try XCTUnwrap(parsedClaude.first)
        XCTAssertEqual(opusLimit.id, "claude-opus-5")
        XCTAssertEqual(opusLimit.title, "Opus")
        XCTAssertEqual(opusLimit.window.resetMinutes, 2_520)
        XCTAssertTrue(CompactPopoverView.isWeeklyScopedLimit(opusLimit, providerKey: "claude"))
        XCTAssertFalse(CompactPopoverView.isWeeklyScopedLimit(
            ScopedLimit(id: "claude-5h", title: "Opus 5h", window: .init(percent: 40, resetMinutes: 120)),
            providerKey: "claude"
        ))

        let runtime = makeWindowRuntime(defaults: defaults)
        let claudeOpusAccount = QuotaAccount(
            id: "claude-opus",
            label: "Claude",
            usage: ProviderUsage(scopedLimits: [opusLimit])
        )
        let weeklyAccount = QuotaAccount(
            id: "weekly-only",
            label: "Weekly",
            usage: ProviderUsage(scopedLimits: [
                ScopedLimit(id: "3p-weekly", title: "Claude/GPT 7d", window: .init(percent: 40, resetMinutes: 2_520))
            ])
        )
        let fiveHourAccount = QuotaAccount(
            id: "five-hour-only",
            label: "FiveHour",
            usage: ProviderUsage(scopedLimits: [
                ScopedLimit(id: "3p-5h", title: "Claude/GPT 5h", window: .init(percent: 40, resetMinutes: 120))
            ])
        )
        runtime.model.claude.accounts = [claudeOpusAccount]
        runtime.model.gemini.accounts = [weeklyAccount, fiveHourAccount]

        let width: CGFloat = 372
        let view = CompactPopoverView(model: runtime.model, operations: runtime.operations,
                                      cluster: runtime.cluster, mesh: runtime.mesh, kiwi: runtime.kiwi)
        let host = NSHostingView(rootView: view.providers(PanelTheme(.light)).frame(width: width))
        let size = NSSize(width: width, height: max(host.fittingSize.height, 260))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()

        let sublayers = try XCTUnwrap(host.layer?.sublayers)
        let dividers = sublayers
            .filter { $0.frame.height <= 1.5 && $0.frame.width >= width - 4 }
            .sorted { $0.frame.minY < $1.frame.minY }
        guard dividers.count == 3 else {
            XCTFail("Expected 3 dividers between 4 blocks (Claude, Codex, Gemini #1, Gemini #2), got \(dividers.count)")
            return
        }

        let claudeOpusTicks = sublayers.filter {
            $0.frame.maxY < dividers[0].frame.minY
                && abs($0.frame.width - 2.5) <= 0.5 && abs($0.frame.height - 11) <= 0.5
        }
        let weeklyTicks = sublayers.filter {
            $0.frame.minY > dividers[1].frame.maxY && $0.frame.maxY < dividers[2].frame.minY
                && abs($0.frame.width - 2.5) <= 0.5 && abs($0.frame.height - 11) <= 0.5
        }
        let fiveHourTicks = sublayers.filter {
            $0.frame.minY > dividers[2].frame.maxY
                && abs($0.frame.width - 2.5) <= 0.5 && abs($0.frame.height - 11) <= 0.5
        }
        XCTAssertFalse(claudeOpusTicks.isEmpty, "Claude Opus scoped limit should render a weekly pace tick")
        XCTAssertEqual(Set(claudeOpusTicks.map { Int($0.frame.minX.rounded()) }).count, 1,
                       "Claude Opus should render one pace tick position")
        XCTAssertFalse(weeklyTicks.isEmpty, "3p-weekly scoped limit should render a weekly pace tick")
        XCTAssertEqual(Set(weeklyTicks.map { Int($0.frame.minX.rounded()) }).count, 1,
                       "3p-weekly should render one pace tick position")
        XCTAssertTrue(fiveHourTicks.isEmpty, "3p-5h scoped limit should not render a weekly pace tick")
    }

    func testFormattedPercentPreservesNonZeroAndNonExhaustedBoundaries() {
        let cases: [(Double, String)] = [
            (0, "0%"),
            (-5, "0%"),
            (0.01, "<1%"),
            (0.4, "<1%"),
            (1, "1%"),
            (42.6, "43%"),
            (99.4, "99%"),
            (99.6, ">99%"),
            (99.99, ">99%"),
            (100, "100%"),
            (105, "100%"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(CompactPopoverView.formattedPercent(input), expected, "Input \(input)")
        }

        let nearFullTooltip = CompactPopoverView.metricTooltip(percent: 99.6, resetMinutes: 60)
        XCTAssertTrue(nearFullTooltip.contains(">99%"))
        XCTAssertFalse(nearFullTooltip.contains("100%"))

        let nearZeroTooltip = CompactPopoverView.metricTooltip(percent: 0.4, resetMinutes: 60)
        XCTAssertTrue(nearZeroTooltip.contains("<1%"))
        XCTAssertFalse(nearZeroTooltip.contains("0%"))

        let extraLabel = CompactPopoverView.extraUsageAccessibilityLabel(
            ExtraUsage(used: 99.6, limit: 100, percent: 99.6, unit: "USD")
        )
        XCTAssertTrue(extraLabel.contains(">99%"))
        XCTAssertFalse(extraLabel.contains("100%"))
    }

    func testReadCodexInvalidatesCacheOnDayAndTimeZoneChanges() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("codex-cache-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let eventDate = try XCTUnwrap(StatusService.timestamp("2026-07-22T01:00:00Z"))
        let sameDayDate = try XCTUnwrap(StatusService.timestamp("2026-07-22T10:00:00Z"))
        let nextDayDate = try XCTUnwrap(StatusService.timestamp("2026-07-23T10:00:00Z"))
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let utcMinus8 = try XCTUnwrap(TimeZone(secondsFromGMT: -8 * 3600))

        let lines = [
            #"{"timestamp":"2026-07-22T01:00:00Z","payload":{"type":"turn_context","model":"gpt-5.4"}}"#,
            #"{"timestamp":"2026-07-22T01:00:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":350000,"input_tokens":300000,"cached_input_tokens":0,"output_tokens":50000,"reasoning_output_tokens":0}}}}"#,
        ]
        let fileURL = tempDir.appendingPathComponent("session.jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: fileURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: eventDate], ofItemAtPath: fileURL.path)

        let service = StatusService(usage: UsageFetcher())
        let first = service.readCodex(in: utc, prices: [:], root: tempDir, now: sameDayDate)
        XCTAssertEqual(first.tokensToday, 350_000)

        let shiftedTimeZone = service.readCodex(in: utcMinus8, prices: [:], root: tempDir, now: sameDayDate)
        XCTAssertEqual(shiftedTimeZone.tokensToday, 0)

        let restoredUTC = service.readCodex(in: utc, prices: [:], root: tempDir, now: sameDayDate)
        XCTAssertEqual(restoredUTC.tokensToday, 350_000)

        let nextDay = service.readCodex(in: utc, prices: [:], root: tempDir, now: nextDayDate)
        XCTAssertEqual(nextDay.tokensToday, 0)
    }

    @MainActor
    func testGeminiPrimaryLabelUsesFiveHourForAntigravityAndPrimaryForGeminiCLI() {
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }

        let agyID = "auto-111111"
        let cliID = "auto-222222"
        let agyAccount = QuotaAccount(
            id: agyID,
            label: QuotaIdentity.automaticLabel(agyID, product: "Antigravity"),
            usage: ProviderUsage(primary: .init(percent: 20))
        )
        let cliAccount = QuotaAccount(
            id: cliID,
            label: QuotaIdentity.automaticLabel(cliID, product: "Gemini CLI"),
            usage: ProviderUsage(primary: .init(percent: 30))
        )
        let namedCLIAccount = QuotaAccount(
            id: "work-gemini",
            label: "Work",
            usage: ProviderUsage(primary: .init(percent: 45), primaryIsFiveHour: false)
        )
        let namedAgyAccount = QuotaAccount(
            id: "work-agy",
            label: "Work",
            usage: ProviderUsage(primary: .init(percent: 45), primaryIsFiveHour: true)
        )
        let anonymousCLIStatus = AgentStatus(primary: .init(percent: 25), primaryIsFiveHour: false)
        let anonymousAgyStatus = AgentStatus(primary: .init(percent: 25), primaryIsFiveHour: true)
        let legacyNamedAccount = QuotaAccount(
            id: "legacy-work",
            label: "Work",
            usage: ProviderUsage(primary: .init(percent: 35))
        )
        let anonymousLongResetStatus = AgentStatus(primary: .init(percent: 25, resetMinutes: 600))
        let anonymousShortResetStatus = AgentStatus(primary: .init(percent: 25, resetMinutes: 240))
        let unidentifiedDeviceAccount = QuotaAccount(
            id: "node-abcdef123456",
            label: "LinuxBox",
            usage: ProviderUsage(primary: .init(percent: 40)),
            unidentified: true
        )

        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            XCTAssertEqual(CompactPopoverView.primaryWindowLabel(providerName: "Claude"), "5h")
            XCTAssertEqual(CompactPopoverView.primaryWindowLabel(providerName: "Codex"), "5h")
            XCTAssertEqual(CompactPopoverView.primaryWindowLabel(providerName: "Gemini"), "5h")
            XCTAssertEqual(CompactPopoverView.primaryWindowLabel(providerName: "Gemini", account: agyAccount), "5h")
            XCTAssertEqual(
                CompactPopoverView.primaryWindowLabel(providerName: "Gemini", account: cliAccount),
                tr("主额度", "Primary")
            )
            XCTAssertEqual(
                CompactPopoverView.primaryWindowLabel(providerName: "Gemini", account: namedCLIAccount),
                tr("主额度", "Primary")
            )
            XCTAssertEqual(CompactPopoverView.primaryWindowLabel(providerName: "Gemini", account: namedAgyAccount), "5h")
            XCTAssertEqual(
                CompactPopoverView.primaryWindowLabel(providerName: "Gemini", account: legacyNamedAccount),
                tr("主额度", "Primary")
            )
            XCTAssertEqual(
                CompactPopoverView.primaryWindowLabel(providerName: "Gemini", account: unidentifiedDeviceAccount),
                tr("主额度", "Primary")
            )
            XCTAssertEqual(
                CompactPopoverView.primaryWindowLabel(providerName: "Gemini", status: anonymousCLIStatus),
                tr("主额度", "Primary")
            )
            XCTAssertEqual(CompactPopoverView.primaryWindowLabel(providerName: "Gemini", status: anonymousAgyStatus), "5h")
            XCTAssertEqual(
                CompactPopoverView.primaryWindowLabel(providerName: "Gemini", status: anonymousLongResetStatus),
                tr("主额度", "Primary")
            )
            XCTAssertEqual(CompactPopoverView.primaryWindowLabel(providerName: "Gemini", status: anonymousShortResetStatus), "5h")
        }
    }

    @MainActor
    func testPlanBadgesFitCompactPopoverWithLongEmailsInChineseAndEnglish() throws {
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }

        let runtime = makeWindowRuntime(defaults: defaults)
        let model = runtime.model
        let longEmail = "very.long.enterprise.engineering.account.name@subdomain.example.org"
        model.claude.accounts = [
            QuotaAccount(
                id: "auto-claude1",
                label: "Account CLAUDE1",
                usage: ProviderUsage(primary: .init(percent: 34, resetMinutes: 120), weekly: .init(percent: 58, resetMinutes: 4_320)),
                email: longEmail,
                plan: "Max 20x"
            )
        ]
        model.claude.needsInput = true
        model.codex.accounts = [
            QuotaAccount(
                id: "auto-codex1",
                label: "Account CODEX1",
                usage: ProviderUsage(primary: .init(percent: 20, resetMinutes: 90), weekly: .init(percent: 40, resetMinutes: 5_000)),
                email: longEmail,
                plan: "Pro Lite"
            )
        ]
        let agyID = "auto-332f10"
        let cliID = "auto-ebddba"
        model.gemini.accounts = [
            QuotaAccount(
                id: agyID,
                label: QuotaIdentity.automaticLabel(agyID, product: "Antigravity"),
                usage: ProviderUsage(primary: .init(percent: 15, resetMinutes: 180), weekly: .init(percent: 50, resetMinutes: 6_000)),
                email: longEmail,
                plan: "Ultra"
            ),
            QuotaAccount(
                id: cliID,
                label: QuotaIdentity.automaticLabel(cliID, product: "Gemini CLI"),
                usage: ProviderUsage(primary: .init(percent: 10, resetMinutes: 240)),
                email: longEmail,
                plan: "Standard"
            ),
        ]

        let width: CGFloat = 372
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            model.language = language
            let view = CompactPopoverView(
                model: model, operations: runtime.operations,
                cluster: runtime.cluster, mesh: runtime.mesh, kiwi: runtime.kiwi
            )
            let row = NSHostingController(rootView: view.providers(PanelTheme(.light)))
            let compactSize = row.sizeThatFits(in: NSSize(width: width, height: 900))
            let wideSize = row.sizeThatFits(in: NSSize(width: 900, height: 900))
            XCTAssertLessThanOrEqual(compactSize.width, width + 0.5)
            XCTAssertEqual(compactSize.height, wideSize.height, accuracy: 1.0,
                           "Plan badge alongside long email must not wrap or inflate popover row height")
        }
    }

    @MainActor
    func testCompactPopoverOmitsAntigravityPrefixButPreservesGeminiCLIAndUnidentifiedCaptions() throws {
        // 1. Two Antigravity accounts with emails omit the "Antigravity" prefix.
        let agyFirstID = "auto-111111"
        let agySecondID = "auto-222222"
        let agyFirst = QuotaAccount(
            id: agyFirstID,
            label: QuotaIdentity.automaticLabel(agyFirstID, product: "Antigravity"),
            usage: ProviderUsage(primary: .init(percent: 15, resetMinutes: 180), weekly: .init(percent: 30, resetMinutes: 5_040)),
            email: "first@example.test"
        )
        let agySecond = QuotaAccount(
            id: agySecondID,
            label: QuotaIdentity.automaticLabel(agySecondID, product: "Antigravity"),
            usage: ProviderUsage(primary: .init(percent: 25, resetMinutes: 120), weekly: .init(percent: 45, resetMinutes: 2_520)),
            email: "second@example.test"
        )
        let twoAgy = [agyFirst, agySecond]
        XCTAssertEqual(CompactPopoverView.accountLabel(agyFirst, among: twoAgy), "first@example.test")
        XCTAssertEqual(CompactPopoverView.accountLabel(agySecond, among: twoAgy), "second@example.test")

        // 2. Mixed Antigravity + Gemini CLI accounts: Antigravity omits prefix, Gemini CLI keeps it.
        let cliID = "auto-333333"
        let cliAccount = QuotaAccount(
            id: cliID,
            label: QuotaIdentity.automaticLabel(cliID, product: "Gemini CLI"),
            usage: ProviderUsage(primary: .init(percent: 20, resetMinutes: 240)),
            email: "cli@example.test"
        )
        let mixed = [agyFirst, cliAccount]
        XCTAssertEqual(CompactPopoverView.accountLabel(agyFirst, among: mixed), "first@example.test")
        XCTAssertEqual(CompactPopoverView.accountLabel(cliAccount, among: mixed), "Gemini CLI · cli@example.test")

        // 3. Same-email Antigravity + Gemini CLI accounts remain disambiguated without colliding headings.
        let sameAgyID = "auto-aaaa11"
        let sameCLIID = "auto-bbbb22"
        let sameAgy = QuotaAccount(
            id: sameAgyID,
            label: QuotaIdentity.automaticLabel(sameAgyID, product: "Antigravity"),
            usage: ProviderUsage(primary: .init(percent: 10, resetMinutes: 180)),
            email: "user@example.test"
        )
        let sameCLI = QuotaAccount(
            id: sameCLIID,
            label: QuotaIdentity.automaticLabel(sameCLIID, product: "Gemini CLI"),
            usage: ProviderUsage(primary: .init(percent: 20, resetMinutes: 240)),
            email: "user@example.test"
        )
        let sameEmailPool = [sameAgy, sameCLI]
        let sameAgyHeading = CompactPopoverView.accountLabel(sameAgy, among: sameEmailPool)
        let sameCLIHeading = CompactPopoverView.accountLabel(sameCLI, among: sameEmailPool)
        XCTAssertEqual(sameAgyHeading, "user@example.test · AAAA11")
        XCTAssertEqual(sameCLIHeading, "Gemini CLI · user@example.test · BBBB22")
        XCTAssertNotEqual(sameAgyHeading, sameCLIHeading)

        // 4. Unidentified account preserves the "Account unknown" / "账号未识别" caption.
        let unknownID = "auto-999999"
        let unknownAccount = QuotaAccount(
            id: unknownID,
            label: QuotaIdentity.automaticLabel(unknownID, product: "Antigravity"),
            usage: ProviderUsage(primary: .init(percent: 5, resetMinutes: 120)),
            unidentified: true
        )
        let unknownHeading = CompactPopoverView.accountLabel(unknownAccount, among: [agyFirst, unknownAccount])
        XCTAssertTrue(unknownHeading.hasPrefix("\(tr("账号未识别", "Account unknown")) · "),
                      "Expected unidentified caption prefix, got: \(unknownHeading)")

        // 5. Rendering CompactPopoverView.providers at 372pt with 2 Antigravity accounts + Pro/Ultra badges + working state.
        let runtime = makeWindowRuntime(defaults: defaults)
        let model = runtime.model
        let proID = "auto-pro111"
        let ultraID = "auto-ult222"
        model.gemini.state = "working"
        model.gemini.accounts = [
            QuotaAccount(
                id: proID,
                label: QuotaIdentity.automaticLabel(proID, product: "Antigravity"),
                usage: ProviderUsage(primary: .init(percent: 18, resetMinutes: 180), weekly: .init(percent: 42, resetMinutes: 5_040)),
                email: "alpha.1@example.test",
                plan: "Pro"
            ),
            QuotaAccount(
                id: ultraID,
                label: QuotaIdentity.automaticLabel(ultraID, product: "Antigravity"),
                usage: ProviderUsage(primary: .init(percent: 32, resetMinutes: 120), weekly: .init(percent: 64, resetMinutes: 2_520)),
                email: "bravo.2@example.test",
                plan: "Ultra"
            ),
        ]

        let width: CGFloat = 372
        let view = CompactPopoverView(
            model: model, operations: runtime.operations,
            cluster: runtime.cluster, mesh: runtime.mesh, kiwi: runtime.kiwi
        )
        let row = NSHostingController(rootView: view.providers(PanelTheme(.light)))
        let compactSize = row.sizeThatFits(in: NSSize(width: width, height: 900))
        let wideSize = row.sizeThatFits(in: NSSize(width: 900, height: 900))
        XCTAssertLessThanOrEqual(compactSize.width, width + 0.5)
        XCTAssertEqual(compactSize.height, wideSize.height, accuracy: 1.0,
                       "Gemini account headings with Pro/Ultra badges and working state must not wrap at 372pt")

        let enhancedAttr = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previousEnhanced = NSApplication.shared.accessibilityAttributeValue(enhancedAttr)
        NSApplication.shared.accessibilitySetValue(kCFBooleanTrue, forAttribute: enhancedAttr)
        defer {
            NSApplication.shared.accessibilitySetValue(previousEnhanced ?? kCFBooleanFalse, forAttribute: enhancedAttr)
        }
        let host = NSHostingView(rootView: view.providers(PanelTheme(.light)).frame(width: width))
        let size = NSSize(width: width, height: max(host.fittingSize.height, 260))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        var labels: [String] = []
        var visited = Set<ObjectIdentifier>()
        func stringValue(_ obj: NSObject, _ selector: Selector) -> String? {
            guard obj.responds(to: selector) else { return nil }
            return obj.perform(selector)?.takeUnretainedValue() as? String
        }
        func collect(_ element: AnyObject) {
            let id = ObjectIdentifier(element)
            guard visited.insert(id).inserted else { return }
            if let obj = element as? NSObject {
                for sel in [
                    #selector(NSAccessibilityProtocol.accessibilityLabel),
                    #selector(NSAccessibilityProtocol.accessibilityTitle),
                    #selector(NSAccessibilityProtocol.accessibilityValue),
                ] {
                    if let text = stringValue(obj, sel), !text.isEmpty { labels.append(text) }
                }
                let childrenSel = #selector(NSAccessibilityProtocol.accessibilityChildren)
                if obj.responds(to: childrenSel),
                   let children = obj.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children { collect(child as AnyObject) }
                }
            }
            if let view = element as? NSView {
                for subview in view.subviews { collect(subview) }
            }
        }
        collect(host)
        let combined = labels.joined(separator: "\n")
        XCTAssertTrue(combined.contains("alpha.1@example.test"), "Missing first email in accessibility tree: \(combined)")
        XCTAssertTrue(combined.contains("bravo.2@example.test"), "Missing second email in accessibility tree: \(combined)")
        XCTAssertTrue(combined.contains("Pro"), "Missing Pro badge in accessibility tree: \(combined)")
        XCTAssertTrue(combined.contains("Ultra"), "Missing Ultra badge in accessibility tree: \(combined)")
        XCTAssertFalse(combined.contains("Antigravity ·"), "Unexpected Antigravity prefix in compact popover: \(combined)")
    }
}
