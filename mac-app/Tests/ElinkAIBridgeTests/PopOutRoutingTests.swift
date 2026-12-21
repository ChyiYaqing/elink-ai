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
        let view = SessionsWorkspaceView(model: model, windowModel: window, theme: PanelTheme(.light))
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
    func testSecondaryWeeklyUsageWarnsAndIdentifiesPeakAccountInTooltip() {
        let first = QuotaAccount(id: "a", label: "Primary", usage: ProviderUsage(weekly: .init(percent: 20)))
        let second = QuotaAccount(id: "b", label: "Work", usage: ProviderUsage(weekly: .init(percent: 100)))
        let summary = CompactPopoverView.summary(first.status, accounts: [first, second])
        XCTAssertTrue(summary.warning)
        XCTAssertTrue(summary.text.contains("7d 100%"))
        XCTAssertTrue(summary.tooltip.contains("Work · 7d 100%"))

        var other = QuotaAccount(id: "c", label: "Other", usage: ProviderUsage(weekly: .init(percent: 50)))
        let healthy = CompactPopoverView.summary(first.status, accounts: [first, other])
        XCTAssertFalse(healthy.warning)
        XCTAssertTrue(healthy.tooltip.contains("Other · 7d 50%"))
        other.usage.weekly.percent = 51
        XCTAssertTrue(CompactPopoverView.summary(first.status, accounts: [first, other]).warning)
        other.usage.error = "HTTP 500"
        let mixed = CompactPopoverView.summary(first.status, accounts: [first, other, second])
        XCTAssertTrue(mixed.text.contains("7d 100%"))
        XCTAssertTrue(mixed.text.contains(tr("更新失败", "Update failed")))
        XCTAssertTrue(mixed.tooltip.contains("Other · 7d 51% · " + tr("更新失败", "Update failed") + " · HTTP 500"))
    }

    @MainActor
    func testSecondaryCachedPeakShowsAgeInSummaryAndAccountDetail() {
        let now = Date(timeIntervalSince1970: 10_000)
        let first = QuotaAccount(id: "a", label: "Primary", usage: ProviderUsage(weekly: .init(percent: 20)))
        let cached = ProviderUsage(weekly: .init(percent: 95), fetchedAt: now.addingTimeInterval(-7200), isCached: true)
        let second = QuotaAccount(id: "b", label: "Work", usage: cached)
        let summary = CompactPopoverView.summary(first.status, accounts: [first, second], now: now)
        let age = tr("缓存 · 2小时前", "Cached · 2h ago")
        XCTAssertTrue(summary.warning)
        XCTAssertTrue(summary.text.contains(age))
        XCTAssertTrue(summary.text.contains("7d 95%"))
        XCTAssertEqual(summary.tooltip.components(separatedBy: "\n").last, "Work · 7d 95% · " + age)
    }

    @MainActor
    func testSecondaryRateLimitShowsExceededQuotaAndReset() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let first = QuotaAccount(id: "a", label: "Primary", usage: ProviderUsage(weekly: .init(percent: 20)))
        let usage = ProviderUsage(weekly: .init(percent: 100, resetMinutes: 30), error: "HTTP 429")
        let second = QuotaAccount(id: "b", label: "Work", usage: usage)
        let summary = CompactPopoverView.summary(first.status, accounts: [first, second], now: now)
        let notice = try XCTUnwrap(UsagePresentation.notice(second.status, now: now))
        XCTAssertTrue(summary.warning)
        XCTAssertTrue(summary.text.contains(tr("已达到用量上限", "Usage limit reached")))
        XCTAssertTrue(summary.tooltip.contains("Work · 7d 100% · " + notice.text))
        XCTAssertFalse(summary.tooltip.contains(tr("更新失败", "Update failed")))
        XCTAssertFalse(summary.tooltip.contains("HTTP 429"))
    }

    @MainActor
    func testSecondaryCachedRateLimitSuppressesNoticeOnlyWhileFresh() {
        let now = Date(timeIntervalSince1970: 10_000)
        let first = QuotaAccount(id: "a", label: "Primary", usage: ProviderUsage(weekly: .init(percent: 20)))
        for minutes in [5, 20] {
            let usage = ProviderUsage(weekly: .init(percent: 30), error: "HTTP 429",
                                      fetchedAt: now.addingTimeInterval(-Double(minutes * 60)), isCached: true)
            let second = QuotaAccount(id: "b", label: "Work", usage: usage)
            let summary = CompactPopoverView.summary(first.status, accounts: [first, second], now: now)
            XCTAssertTrue(summary.warning)
            XCTAssertTrue(summary.text.contains(tr("缓存", "Cached")))
            XCTAssertEqual(summary.text.contains(tr("用量更新受限", "Usage updates limited")), minutes == 20)
            XCTAssertFalse(summary.tooltip.contains(tr("更新失败", "Update failed")))
            XCTAssertFalse(summary.tooltip.contains("HTTP 429"))
        }
    }

    @MainActor
    func testSecondaryExhaustedWindowsWarnDespiteLowWeeklyUsage() {
        let usage = ProviderUsage(primary: .init(percent: 10), weekly: .init(percent: 20))
        let first = QuotaAccount(id: "a", label: "Primary", usage: usage)
        for window in ["5h", "Opus"] {
            var second = QuotaAccount(id: "b", label: "Work", usage: usage)
            if window == "5h" {
                second.usage.primary.percent = 100
            } else {
                second.usage.scopedLimits = [ScopedLimit(id: "opus", title: window, window: .init(percent: 100))]
            }
            let summary = CompactPopoverView.summary(first.status, accounts: [first, second])
            XCTAssertTrue(summary.warning)
            XCTAssertTrue(summary.text.contains("\(window) 100%"))
            XCTAssertTrue(summary.tooltip.contains("Work · 7d 20% · \(window) 100%"))
        }
    }

    @MainActor
    func testDuplicateQuotaNamesUseDistinctSuffixesInHeadingAndTooltip() {
        let first = QuotaAccount(id: "auto-abc123", label: "Work", usage: ProviderUsage())
        let second = QuotaAccount(id: "auto-def456", label: "Work", usage: ProviderUsage())
        let accounts = [first, second]
        let identity = CompactPopoverView.quotaIdentity(AgentStatus(accounts: accounts), localEmail: nil)
        let summary = CompactPopoverView.summary(first.status, accounts: accounts)
        XCTAssertEqual(identity.heading, "Work · ABC123")
        XCTAssertEqual(summary.tooltip.split(separator: "\n").last, "Work · DEF456")
    }

    @MainActor
    func testDuplicateQuotaNamesWithMatchingSuffixUseFullIDs() {
        let work = QuotaAccount(id: "work-claude", label: "Claude", usage: ProviderUsage())
        let home = QuotaAccount(id: "home-claude", label: "Claude", usage: ProviderUsage())
        for (first, second) in [(work, home), (home, work)] {
            let accounts = [first, second]
            XCTAssertEqual(UsagePresentation.QuotaOwner(first, among: accounts).headingSuffix, first.id)
            let identity = CompactPopoverView.quotaIdentity(AgentStatus(accounts: accounts), localEmail: nil)
            let summary = CompactPopoverView.summary(first.status, accounts: accounts)
            XCTAssertEqual(identity.heading, "Claude · \(first.id)")
            XCTAssertEqual(summary.tooltip.components(separatedBy: "\n").last, "Claude · \(second.id)")
        }
    }

    @MainActor
    func testCachedQuotaWarnsWithActualAgeEvenWithoutNotice() throws {
        let now = Date()
        for (minutes, error) in [(20, nil), (5, "HTTP 429"), (20, "HTTP 429")] {
            let status = AgentStatus(primary: .init(percent: 30), error: error,
                                     usageFetchedAt: now.addingTimeInterval(-Double(minutes * 60)), usageCached: true)
            if error == nil || minutes < 10 { XCTAssertNil(UsagePresentation.notice(status, now: now)) }
            let summary = CompactPopoverView.summary(status, accounts: [], now: now)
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

        let firstHeading = "Antigravity · first@example.test"
        let secondHeading = "Antigravity · second@example.test"
        XCTAssertEqual(CompactPopoverView.quotaIdentity(runtime.model.gemini, localEmail: nil).heading, firstHeading)
        let secondOwner = UsagePresentation.QuotaOwner(secondAccount, among: [firstAccount, secondAccount])
        XCTAssertEqual([secondOwner.identityCaption, secondOwner.heading, secondOwner.headingSuffix]
            .compactMap { $0 }.joined(separator: " · "), secondHeading)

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

        let fallback = "Updated 1m ago"
        XCTAssertEqual(CompactPopoverView.headerSubtitle(totalTokens: 0, updatedText: fallback), fallback)
        XCTAssertEqual(CompactPopoverView.headerSubtitle(totalTokens: -10, updatedText: fallback), fallback)
        let activeSubtitle = CompactPopoverView.headerSubtitle(totalTokens: 1_500_000, updatedText: fallback)
        XCTAssertTrue(activeSubtitle.contains("1.5M"))
        XCTAssertTrue(activeSubtitle.contains("TOKENS"))
    }
}
