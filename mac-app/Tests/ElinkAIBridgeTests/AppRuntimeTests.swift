import Combine
import XCTest
@testable import ElinkAIBridge

final class AppRuntimeTests: XCTestCase {
    private func makeRuntime(kiwiResponse: KiwiVMMonitor.HTTPResult? = nil,
                             usageFetcher: UsageFetcher? = nil,
                             sessionMonitor: AgentSessionMonitor = AgentSessionMonitor(),
                             configure: (inout AppRuntime.Hooks) -> Void = { _ in }) throws -> AppRuntime {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = directory.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: directory)
        }
        let store = UsageStore(path: directory.appendingPathComponent("usage.db").path)
        let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "local", nodeName: "Test Mac", clusterID: nil, clusterSecret: nil, timezone: nil
        ))
        let usage = usageFetcher ?? UsageFetcher(
            accounts: QuotaConfiguration(invalid: true),
            antigravityStatuslinePath: directory.appendingPathComponent("missing").path
        )
        let updater = UpdateChecker(defaults: defaults)
        updater.setAutomaticallyChecks(false)
        var hooks = AppRuntime.Hooks()
        hooks.readClaudeToken = { nil }
        hooks.removeClaudeToken = {}
        hooks.deviceConnectionEnabled = { false }
        hooks.setDeviceConnectionEnabled = { _ in }
        hooks.reloadDevice = { _ in }
        hooks.localIPv4 = { "192.0.2.1" }
        hooks.reloadSnapshot = { _ in }
        hooks.pollSessions = { _, completion in completion([]) }
        configure(&hooks)
        let runtime = AppRuntime(
            status: StatusService(usage: usage, store: store, cluster: cluster), usage: usage, cluster: cluster,
            link: LinkMonitor(store: store, nodeID: { "local" }),
            mesh: MeshMonitor(store: store, lighthouseURL: nil),
            kiwi: KiwiVMMonitor(credentials: [], requestHandler: { _ in kiwiResponse }),
            port: 8765, updater: updater, vpsStore: KiwiVMCredentialStore(store: store),
            sessionMonitor: sessionMonitor, hooks: hooks
        )
        return runtime
    }

    private func session(_ id: String, modified: Date = Date()) -> AgentSession {
        AgentSession(id: id, kind: .claude, title: "Project", snippet: "", model: "Claude",
                     lastModified: modified, isLive: true)
    }

    @MainActor
    func testPanelOverlayShimsOnlyDismissTheirOwnPage() throws {
        let runtime = try makeRuntime()
        let model = runtime.model
        let view = UsagePanelView(model: model, cluster: runtime.cluster,
                                  mesh: runtime.mesh, kiwi: runtime.kiwi)
        XCTAssertFalse(view.overlayVisible)
        model.showReceipt = true
        model.showMesh = true
        model.showReceipt = false
        XCTAssertTrue(model.showMesh)
        XCTAssertEqual(model.overlay, .mesh)
        model.showReceipt = true
        XCTAssertFalse(model.showMesh)
        model.statsProvider = "codex"
        XCTAssertFalse(model.showReceipt)
        XCTAssertEqual(model.overlay, .stats(provider: "codex"))
        model.showVPS = true
        model.statsProvider = nil
        model.inspectedSession = nil
        XCTAssertTrue(model.showVPS)
        let selected = session("one")
        model.inspectedSession = selected
        model.showVPS = false
        XCTAssertEqual(model.overlay, .session(selected))
        XCTAssertNotEqual(model.overlay, .session(session("one", modified: .distantPast)))
        XCTAssertTrue(view.overlayVisible)
        model.inspectedSession = nil
        XCTAssertEqual(model.overlay, .none)
        XCTAssertFalse(view.overlayVisible)
    }

    @MainActor
    func testClosingPopoverDetailCancelsOnlyQueuedPopoverInspection() throws {
        let started = expectation(description: "inspection queue busy")
        let release = DispatchSemaphore(value: 0)
        let monitor = AgentSessionMonitor { session in
            XCTAssertNotEqual(session.id, "popover")
            if session.id == "blocking" {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
            }
            return SessionInspection(metrics: session.metrics, steps: [])
        }
        let runtime = try makeRuntime(sessionMonitor: monitor)
        let window = UUID()
        runtime.registerSurface(.popover)
        runtime.registerSurface(.mainWindow(window))
        defer {
            runtime.unregisterSurface(.popover)
            runtime.unregisterSurface(.mainWindow(window))
        }
        let delivered = expectation(description: "main window inspection delivered")
        monitor.inspect(session: session("blocking")) { _ in }
        wait(for: [started], timeout: 3)
        runtime.model.onInspectSession?(session("popover"), UISurfaceID.popover) { _ in
            XCTFail("Closed popover received result")
        }
        runtime.model.onInspectSession?(session("window"), window) { _ in delivered.fulfill() }
        runtime.model.onCloseSessionInspection?()
        release.signal()
        wait(for: [delivered], timeout: 3)
    }

    @MainActor
    func testSettingsSurfaceDoesNotReplacePanelDetails() throws {
        let runtime = try makeRuntime()
        let model = runtime.model
        runtime.registerSurface(.popover)
        let pages: [PanelOverlay] = [.stats(provider: "codex"), .receipt, .mesh, .vps, .session(session("one"))]
        for page in pages {
            model.overlay = page
            runtime.registerSurface(.settings)
            XCTAssertEqual(model.overlay, page)
            runtime.unregisterSurface(.settings)
            XCTAssertEqual(model.overlay, page)
        }
        runtime.unregisterSurface(.popover)
        XCTAssertEqual(model.overlay, .none)
    }

    @MainActor
    func testOnlyFirstSurfaceRefreshesMeshBeforeFirstProbeCompletes() throws {
        var probes = 0
        let runtime = try makeRuntime {
            $0.meshRefreshIfStale = { _ in probes += 1 }
        }
        let window = UISurfaceID.mainWindow(UUID())
        runtime.registerSurface(.popover)
        runtime.registerSurface(window)
        XCTAssertNil(runtime.mesh.updatedAt)
        XCTAssertEqual(probes, 1)
        runtime.unregisterSurface(.popover)
        runtime.unregisterSurface(window)
        runtime.registerSurface(.popover)
        XCTAssertEqual(probes, 2)
        runtime.unregisterSurface(.popover)
    }

    @MainActor
    func testOnlyFirstSurfaceRequestsMeteredRefreshWhileKiwiHasNoResult() throws {
        var refreshes = 0
        let runtime = try makeRuntime {
            $0.kiwiRefreshIfStale = { _ in refreshes += 1 }
        }
        runtime.registerSurface(.popover)
        XCTAssertEqual(refreshes, 1)
        runtime.registerSurface(.settings)
        XCTAssertNil(runtime.kiwi.updatedAt)
        XCTAssertEqual(refreshes, 1)
        runtime.unregisterSurface(.popover)
        runtime.unregisterSurface(.settings)
        runtime.registerSurface(.popover)
        XCTAssertEqual(refreshes, 2)
        runtime.unregisterSurface(.popover)
    }

    @MainActor
    func testSecondSurfacePreservesDraftsAndSettingsMessage() throws {
        let runtime = try makeRuntime()
        let model = runtime.model
        runtime.registerSurface(.popover)
        model.deviceHost = "draft.local:9999"
        model.lighthouseURL = "https://draft.invalid"
        model.settingsMessage = "editing"
        runtime.registerSurface(.settings)
        XCTAssertEqual(model.deviceHost, "draft.local:9999")
        XCTAssertEqual(model.lighthouseURL, "https://draft.invalid")
        XCTAssertEqual(model.settingsMessage, "editing")
        runtime.unregisterSurface(.popover)
        runtime.unregisterSurface(.settings)
        runtime.registerSurface(.popover)
        XCTAssertEqual(model.deviceHost, DeviceClient.host)
        XCTAssertEqual(model.lighthouseURL, MeshMonitor.lighthouse)
        XCTAssertNil(model.settingsMessage)
        runtime.unregisterSurface(.popover)
    }

    @MainActor
    func testRestoringSettingsSyncsDiscoveredHostUnlessEdited() throws {
        let previous = UserDefaults.standard.object(forKey: "elink_device_host")
        defer { UserDefaults.standard.set(previous, forKey: "elink_device_host") }
        DeviceClient.host = "initial.local"
        let runtime = try makeRuntime {
            $0.deviceConnectionEnabled = { true }
            $0.autoPair = { _, finish in
                DeviceClient.host = "paired.local"
                finish(DeviceClient.host)
            }
        }
        let model = runtime.model
        runtime.registerSurface(.settings)
        defer { runtime.unregisterSurface(.settings) }
        runtime.isSettingsWindowOpen = { true }
        func restoreAfterDiscovery(_ host: String) {
            runtime.unregisterSurface(.settings)
            DeviceClient.host = host
            runtime.registerSurface(.settings)
        }

        model.lighthouseURL = "https://draft.invalid"
        model.settingsMessage = "editing"
        restoreAfterDiscovery("discovered.local")
        XCTAssertEqual(model.deviceHost, "discovered.local")
        XCTAssertEqual(model.lighthouseURL, "https://draft.invalid")
        XCTAssertEqual(model.settingsMessage, "editing")

        model.deviceHost = "draft.local"
        restoreAfterDiscovery("changed.local")
        XCTAssertEqual(model.deviceHost, "draft.local")

        model.onSaveHost?(model.deviceHost)
        restoreAfterDiscovery("after-save.local")
        XCTAssertEqual(model.deviceHost, "after-save.local")

        model.onAutoPair?()
        XCTAssertEqual(model.deviceHost, "paired.local")
        restoreAfterDiscovery("after-pair.local")
        XCTAssertEqual(model.deviceHost, "after-pair.local")
    }

    @MainActor
    func testOnlyFirstAndLastSurfaceChangePolling() throws {
        var starts = 0, stops = 0, presentations = 0, reloads = 0
        let runtime = try makeRuntime {
            $0.kiwiStart = { _ in starts += 1 }
            $0.kiwiStop = { _ in stops += 1 }
            $0.readClaudeToken = { presentations += 1; return nil }
            $0.reloadSnapshot = { _ in reloads += 1 }
        }
        let window = UISurfaceID.mainWindow(UUID())
        runtime.registerSurface(.popover)
        XCTAssertEqual(runtime.activeSurfaces, [.popover])
        let timer = try XCTUnwrap(runtime.uiPollTimer)
        XCTAssertTrue(timer.isValid)
        XCTAssertEqual(timer.timeInterval, 3)
        XCTAssertEqual(starts, 1)

        runtime.registerSurface(.popover)
        runtime.unregisterSurface(.settings)
        XCTAssertEqual(presentations, 1)
        XCTAssertEqual(reloads, 1)
        runtime.registerSurface(window)
        XCTAssertEqual(runtime.activeSurfaces, [.popover, window])
        XCTAssertEqual(presentations, 2)
        XCTAssertEqual(reloads, 2)
        runtime.model.inspectedSession = session("one")
        runtime.unregisterSurface(.popover)
        XCTAssertEqual(runtime.activeSurfaces, [window])
        XCTAssertTrue(timer === runtime.uiPollTimer)
        XCTAssertTrue(timer.isValid)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(stops, 0)
        XCTAssertEqual(runtime.model.inspectedSession?.id, "one")

        runtime.unregisterSurface(window)
        runtime.unregisterSurface(window)
        runtime.unregisterSurface(.settings)
        XCTAssertTrue(runtime.activeSurfaces.isEmpty)
        XCTAssertFalse(timer.isValid)
        XCTAssertNil(runtime.uiPollTimer)
        XCTAssertNil(runtime.model.inspectedSession)
        XCTAssertEqual(stops, 1)
    }

    private func enableSessionsForTest() {
        let key = "elink_agent_sessions_enabled"
        let previous = UserDefaults.standard.object(forKey: key)
        addTeardownBlock { UserDefaults.standard.set(previous, forKey: key) }
        AgentSessionMonitor.isEnabled = true
    }

    @MainActor
    func testSessionMonitorResetsOnlyWhenMonitoringIsDisabled() throws {
        enableSessionsForTest()
        var resets: [AgentSessionMonitor] = []
        let runtime = try makeRuntime { hooks in
            let reset = hooks.resetSessions
            hooks.resetSessions = { monitor in
                resets.append(monitor)
                reset(monitor)
            }
        }
        runtime.startBackgroundSessionPolling()
        runtime.registerSurface(.popover)
        runtime.unregisterSurface(.popover)
        XCTAssertTrue(resets.isEmpty)

        runtime.model.onSetAgentSessionsEnabled?(false)
        XCTAssertEqual(resets.count, 1)
        XCTAssertTrue(resets.first === runtime.sessionMonitor)
        runtime.backgroundSessionTimer?.fire()
        XCTAssertEqual(resets.count, 1)

        runtime.model.onSetAgentSessionsEnabled?(true)
        AgentSessionMonitor.isEnabled = false
        runtime.backgroundSessionTimer?.fire()
        XCTAssertEqual(resets.count, 2)
    }

    @MainActor
    func testExternalSessionPreferenceClearsBridgeAndRejectsLateScan() throws {
        enableSessionsForTest()
        var scans = 0
        var finish: (([AgentSession]) -> Void)?
        let runtime = try makeRuntime {
            $0.pollSessions = { _, completion in
                scans += 1
                finish = completion
            }
        }
        let model = runtime.model
        let live = session("live")
        runtime.startBackgroundSessionPolling()
        let timer = try XCTUnwrap(runtime.backgroundSessionTimer)
        finish?([live])
        XCTAssertFalse(runtime.status.applyingQuota(to: BridgeSnapshot()).currentSessions.isEmpty)
        model.inspectedSession = live
        timer.fire()
        AgentSessionMonitor.isEnabled = false
        timer.fire()
        XCTAssertFalse(model.agentSessionsEnabled)
        XCTAssertNil(model.inspectedSession)
        XCTAssertTrue(model.agentSessions.isEmpty)
        XCTAssertTrue(runtime.status.applyingQuota(to: BridgeSnapshot()).currentSessions.isEmpty)
        finish?([live])
        XCTAssertTrue(model.agentSessions.isEmpty)
        XCTAssertTrue(runtime.status.applyingQuota(to: BridgeSnapshot()).currentSessions.isEmpty)
        timer.fire()
        XCTAssertEqual(scans, 2)
        AgentSessionMonitor.isEnabled = true
        timer.fire()
        XCTAssertTrue(model.agentSessionsEnabled)
        XCTAssertEqual(scans, 3)
        finish?([live])
        XCTAssertEqual(model.agentSessions.first?.id, live.id)
        model.inspectedSession = live
        timer.fire()
        AgentSessionMonitor.isEnabled = false
        finish?([live])
        XCTAssertTrue(model.agentSessions.isEmpty)
        XCTAssertEqual(model.overlay, .none)
    }

    @MainActor
    func testReenablingSessionsStartsFreshScanAndRejectsPreviousCompletion() throws {
        enableSessionsForTest()
        var scans: [([AgentSession]) -> Void] = []
        let runtime = try makeRuntime {
            $0.pollSessions = { _, completion in scans.append(completion) }
        }
        runtime.startBackgroundSessionPolling()
        let old = try XCTUnwrap(scans.first)
        runtime.model.onSetAgentSessionsEnabled?(false)
        runtime.model.onSetAgentSessionsEnabled?(true)
        XCTAssertEqual(scans.count, 2)
        old([session("old")])
        XCTAssertTrue(runtime.model.agentSessions.isEmpty)
        XCTAssertTrue(runtime.status.applyingQuota(to: BridgeSnapshot()).currentSessions.isEmpty)
        runtime.backgroundSessionTimer?.fire()
        XCTAssertEqual(scans.count, 2, "Old completion must not unlock the new scan")
        let fresh = session("fresh")
        try XCTUnwrap(scans.last)([fresh])
        XCTAssertEqual(runtime.model.agentSessions.first?.id, fresh.id)
        XCTAssertEqual(runtime.status.applyingQuota(to: BridgeSnapshot()).currentSessions,
                       StatusService.sessionSummaries([fresh]))
    }

    @MainActor
    func testBothTimersShareOneScanAndPublishTheSameSessions() throws {
        enableSessionsForTest()
        var monitors: [AgentSessionMonitor] = []
        var finish: (([AgentSession]) -> Void)?
        let runtime = try makeRuntime {
            $0.pollSessions = { monitor, completion in
                monitors.append(monitor)
                finish = completion
            }
        }
        runtime.startBackgroundSessionPolling()
        let background = try XCTUnwrap(runtime.backgroundSessionTimer)
        XCTAssertEqual(background.timeInterval, 5)
        runtime.registerSurface(.popover)
        let foreground = try XCTUnwrap(runtime.uiPollTimer)
        foreground.fire()
        XCTAssertEqual(monitors.count, 1)
        let first = session("first")
        finish?([first])
        XCTAssertEqual(runtime.model.agentSessions.map(\.id), [first.id])
        XCTAssertEqual(runtime.status.applyingQuota(to: BridgeSnapshot()).currentSessions,
                       StatusService.sessionSummaries([first]))

        background.fire()
        XCTAssertEqual(monitors.count, 1)
        foreground.fire()
        XCTAssertEqual(monitors.count, 2)
        runtime.unregisterSurface(.popover)
        background.fire()
        XCTAssertEqual(monitors.count, 2)
        let second = session("second")
        finish?([second])
        XCTAssertEqual(runtime.model.agentSessions.map(\.id), [second.id])
        XCTAssertEqual(runtime.status.applyingQuota(to: BridgeSnapshot()).currentSessions,
                       StatusService.sessionSummaries([second]))
        background.fire()
        XCTAssertEqual(monitors.count, 3)
        XCTAssertTrue(monitors.allSatisfy { $0 === runtime.sessionMonitor })
        finish?([])
        XCTAssertTrue(runtime.model.agentSessions.isEmpty)
        XCTAssertTrue(runtime.status.applyingQuota(to: BridgeSnapshot()).currentSessions.isEmpty)
    }

    func testOperationScopesAreIndependentAndIdleRemovesTheSlot() {
        let store = AsyncOperationStore()
        store.set(.running(message: "pairing"), for: .deviceAutoPair)
        XCTAssertTrue(store.phase(for: .deviceAutoPair).isRunning)
        XCTAssertEqual(store.phase(for: .claudeTokenValidation), .idle)
        store.set(.failed(message: "invalid"), for: .claudeTokenValidation)
        store.set(.idle, for: .deviceAutoPair)
        XCTAssertNil(store.phases[.deviceAutoPair])
        XCTAssertEqual(store.phase(for: .claudeTokenValidation), .failed(message: "invalid"))
        store.reset(.claudeTokenValidation)
        XCTAssertTrue(store.phases.isEmpty)
    }

    @MainActor
    func testUsageRefreshLeavesRunningPhaseForInvalidConfiguration() throws {
        let finished = expectation(description: "Usage refresh completed")
        let runtime = try makeRuntime {
            $0.reloadSnapshot = { _ in finished.fulfill() }
        }
        runtime.model.onRefreshAll?()
        XCTAssertTrue(runtime.model.refreshingUsage)
        XCTAssertTrue(runtime.operations.phase(for: .usageRefresh).isRunning)
        wait(for: [finished], timeout: 2)
        XCTAssertFalse(runtime.model.refreshingUsage)
        XCTAssertEqual(runtime.operations.phase(for: .usageRefresh),
                       .failed(message: tr("accounts.json 配置无效", "Invalid accounts.json")))
    }

    @MainActor
    func testTokenRemovalSupersedesPendingUsageRefresh() throws {
        var reloads = 0
        let runtime = try makeRuntime {
            $0.reloadSnapshot = { _ in reloads += 1 }
        }
        let done = expectation(description: "Both usage callbacks delivered")
        // 无效配置的 refresh 在主队列异步完成，在两次回调之间检查第一轮是否误写。
        runtime.model.onRefreshAll?()
        DispatchQueue.main.async {
            XCTAssertTrue(runtime.model.refreshingUsage)
            XCTAssertTrue(runtime.operations.phase(for: .usageRefresh).isRunning)
            XCTAssertEqual(reloads, 0)
        }
        XCTAssertEqual(runtime.model.onRemoveClaudeToken?(), true)
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(reloads, 1)
        XCTAssertFalse(runtime.model.refreshingUsage)
        XCTAssertEqual(runtime.operations.phase(for: .usageRefresh),
                       .failed(message: tr("accounts.json 配置无效", "Invalid accounts.json")))
    }

    @MainActor
    func testExplicitMissingCodexFileOutranksAutomaticClaudeCredentialFailure() throws {
        let missing = NSTemporaryDirectory() + UUID().uuidString
        let accounts = QuotaConfiguration(profiles: ["codex": [
            .init(id: "work", label: "Work", source: "oauth", path: missing)
        ]])
        let usage = UsageFetcher(
            accounts: accounts, claudeTokenProvider: { .failure(.claudeKeychain(44)) },
            claudeConfigProvider: { nil }, claudeStatuslinePath: missing,
            geminiCredentialsProvider: { nil }, antigravityStatuslinePath: missing,
            antigravityUsageProvider: { nil }, requestHandler: { _ in nil }
        )
        let done = expectation(description: "Explicit account unavailable")
        let runtime = try makeRuntime(usageFetcher: usage) {
            $0.reloadSnapshot = { _ in done.fulfill() }
        }
        runtime.model.onRefreshAll?()
        wait(for: [done], timeout: 2)
        XCTAssertNotNil(usage.claude.error)
        let error = try XCTUnwrap(usage.accounts(for: "codex")?.first?.usage.error)
        XCTAssertEqual(error, tr("账号数据不可用", "Account data unavailable"))
        XCTAssertEqual(runtime.operations.phase(for: .usageRefresh), .failed(message: error))
    }

    @MainActor
    func testUsageRefreshPrefersCodexRateLimitToMissingClaudeCredentials() throws {
        let missing = NSTemporaryDirectory() + UUID().uuidString
        let usage = UsageFetcher(
            claudeTokenProvider: { .failure(.claudeKeychain(44)) },
            codexCredentialsProvider: { .success(("test-token", nil)) },
            claudeConfigProvider: { nil }, claudeStatuslinePath: missing,
            geminiCredentialsProvider: { nil }, antigravityStatuslinePath: missing,
            antigravityUsageProvider: { nil },
            requestHandler: { _ in .init(data: Data(), status: 429, retryAfter: nil) }
        )
        let done = expectation(description: "Rate limited")
        let runtime = try makeRuntime(usageFetcher: usage) {
            $0.reloadSnapshot = { _ in done.fulfill() }
        }
        runtime.model.onRefreshAll?()
        wait(for: [done], timeout: 2)
        let error = try XCTUnwrap(usage.codex.error)
        XCTAssertTrue(error.contains("429"))
        XCTAssertNotNil(usage.claude.error)
        XCTAssertEqual(runtime.operations.phase(for: .usageRefresh), .failed(message: error))
    }

    @MainActor
    func testUsageRefreshIgnoresUnconfiguredGeminiAndCountsNamedAccounts() throws {
        let path = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let accounts = QuotaConfiguration(profiles: ["claude": [
            .init(id: "missing", label: "Missing", source: "oauth", path: path.path + ".missing"),
            .init(id: "work", label: "Work", source: "oauth", path: path.path)
        ]])
        var requestCount = 0
        let usage = UsageFetcher(
            accounts: accounts, codexCredentialsProvider: { .failure(.missingCodexFile) },
            geminiCredentialsProvider: { nil }, antigravityStatuslinePath: path.path + ".agy",
            antigravityUsageProvider: { nil }, requestHandler: { request in
                requestCount += 1
                guard requestCount == 1, request.value(forHTTPHeaderField: "Authorization") == "Bearer valid" else {
                    return nil
                }
                return .init(data: Data(#"{"five_hour":{"utilization":20}}"#.utf8), status: 200, retryAfter: nil)
            }
        )
        var finished: XCTestExpectation?
        let runtime = try makeRuntime(usageFetcher: usage) {
            $0.reloadSnapshot = { _ in finished?.fulfill() }
        }
        func refresh() -> AsyncOperationPhase {
            let done = expectation(description: "Usage refresh finished")
            finished = done
            runtime.model.onRefreshAll?()
            wait(for: [done], timeout: 2)
            return runtime.operations.phase(for: .usageRefresh)
        }
        guard case .failed = refresh() else { return XCTFail("All configured accounts failed") }
        XCTAssertNil(usage.gemini.error)
        XCTAssertNil(usage.gemini.fetchedAt)
        try Data(#"{"claudeAiOauth":{"accessToken":"valid"}}"#.utf8).write(to: path)
        XCTAssertEqual(refresh(), .succeeded(message: tr("用量刷新完成", "Usage refresh complete")))
        XCTAssertEqual(usage.accounts(for: "claude")?.last?.usage.primary.percent, 20)
        let failure = refresh()
        let cached = try XCTUnwrap(usage.accounts(for: "claude")?.last?.usage)
        XCTAssertTrue(cached.isCached)
        XCTAssertEqual(failure, .failed(message: try XCTUnwrap(cached.error)))
    }

    @MainActor
    func testDisabledAutoPairCannotUpdateNewPairingOrRestoreProgress() throws {
        var attempts: [(progress: (String) -> Void, finish: (String?) -> Void)] = []
        let runtime = try makeRuntime {
            $0.autoPair = { progress, finish in attempts.append((progress, finish)) }
        }
        let model = runtime.model
        model.onSetDeviceConnectionEnabled?(true)
        model.onAutoPair?()
        let old = try XCTUnwrap(attempts.first)
        model.onSetDeviceConnectionEnabled?(false)
        let disabled = model.settingsMessage
        old.progress("stale")
        XCTAssertEqual(model.settingsMessage, disabled)
        XCTAssertEqual(runtime.operations.phase(for: .deviceAutoPair), .idle)
        XCTAssertFalse(model.busy)

        model.onSetDeviceConnectionEnabled?(true)
        model.onAutoPair?()
        let current = try XCTUnwrap(attempts.last)
        model.onAutoPair?()
        XCTAssertEqual(attempts.count, 2)
        model.deviceHost = "draft.local"
        current.progress("current")
        old.progress("stale")
        old.finish("old.local")
        XCTAssertTrue(model.busy)
        XCTAssertEqual(model.deviceHost, "draft.local")
        XCTAssertEqual(model.settingsMessage, "current")
        XCTAssertEqual(runtime.operations.phase(for: .deviceAutoPair), .running(message: "current"))
        current.finish(nil)
        XCTAssertFalse(model.busy)
        let failure = try XCTUnwrap(model.settingsMessage)
        current.progress("late")
        XCTAssertEqual(runtime.operations.phase(for: .deviceAutoPair), .failed(message: failure))
    }

    @MainActor
    func testCopyBridgeAddressUsesCurrentLANAddressAndSkipsCopyWhenOffline() throws {
        var ip: String? = "192.168.1.10"
        var copied: [String] = []
        let runtime = try makeRuntime {
            $0.localIPv4 = { ip }
            $0.copyToPasteboard = { copied.append($0) }
        }
        runtime.registerSurface(.settings)
        defer { runtime.unregisterSurface(.settings) }
        let model = runtime.model
        XCTAssertEqual(model.bridgeAddress, "http://192.168.1.10:8765/v1/status")

        ip = "192.168.2.20"
        model.onCopyBridgeAddress?()
        let base = "http://192.168.2.20:8765"
        XCTAssertEqual(copied, [base])
        XCTAssertEqual(model.bridgeAddress, "\(base)/v1/status")
        XCTAssertEqual(model.settingsMessage, tr("已复制桥接地址：\(base)", "Copied bridge address: \(base)"))

        ip = nil
        model.onCopyBridgeAddress?()
        XCTAssertEqual(copied, [base])
        XCTAssertEqual(model.bridgeAddress, "http://127.0.0.1:8765/v1/status")
        XCTAssertEqual(model.settingsMessage, tr("未找到局域网地址，请连接局域网后重试",
                                                 "No LAN IPv4 address found; connect to your LAN and try again"))
    }

    @MainActor
    func testFailedModeChangeRestoresConfirmedModeAndRetryClearsError() throws {
        var finish: ((Error?) -> Void)?
        let runtime = try makeRuntime {
            $0.deviceConnectionEnabled = { true }
            $0.setMode = { _, completion in finish = completion }
        }
        let model = runtime.model
        model.mode = "claude"
        model.onSetMode?("codex")
        XCTAssertEqual(model.mode, "codex")
        model.onSetMode?("gemini")
        XCTAssertEqual(model.mode, "codex")
        try XCTUnwrap(finish)(BridgeError.message("offline"))
        XCTAssertEqual(model.mode, "claude")
        XCTAssertTrue(model.deviceSummary.contains("offline"))
        XCTAssertEqual(model.deviceActionError, model.deviceSummary)

        model.onSetMode?("gemini")
        XCTAssertNil(model.deviceActionError)
        try XCTUnwrap(finish)(nil)
        XCTAssertNil(model.deviceActionError)
        XCTAssertEqual(model.mode, "gemini")
        model.onSetMode?("claude")
        try XCTUnwrap(finish)(BridgeError.message("offline"))
        model.onSetDeviceConnectionEnabled?(false)
        XCTAssertNil(model.deviceActionError)
        model.onSetMode?("codex")
        XCTAssertEqual(model.mode, "gemini")
    }

    @MainActor
    func testSupersededBridgeResponseCannotOverwriteDeviceAction() throws {
        var bridges: [(Error?) -> Void] = []
        var finishMode: ((Error?) -> Void)?
        let runtime = try makeRuntime {
            $0.setBridge = { _, completion in bridges.append(completion) }
            $0.setMode = { _, completion in finishMode = completion }
        }
        let model = runtime.model
        model.deviceConnectionEnabled = true
        model.onPointHere?()
        model.onPointHere?()
        model.onSetMode?("codex")
        let running = runtime.operations.phase(for: .deviceAction)
        XCTAssertTrue(running.isRunning)
        try XCTUnwrap(bridges.first)(nil)
        XCTAssertEqual(runtime.operations.phase(for: .deviceAction), running)
        XCTAssertNil(model.settingsMessage)
        try XCTUnwrap(finishMode)(BridgeError.message("offline"))
        let failed = runtime.operations.phase(for: .deviceAction)
        XCTAssertEqual(failed, .failed(message: model.deviceSummary))
        try XCTUnwrap(bridges.last)(nil)
        XCTAssertEqual(runtime.operations.phase(for: .deviceAction), failed)
        XCTAssertNil(model.settingsMessage)
        XCTAssertFalse(model.busy)
    }

    @MainActor
    func testLateVPSSaveDefersPollingUntilASurfaceReopens() throws {
        let response = KiwiVMMonitor.HTTPResult(data: Data(#"{"plan":"test"}"#.utf8), status: 200)
        var starts = 0
        let runtime = try makeRuntime(kiwiResponse: response) {
            $0.kiwiStart = { _ in starts += 1 }
        }
        let saved = expectation(description: "KiwiVM credentials saved")
        runtime.registerSurface(.popover)
        runtime.model.onSaveVPS?("123", "Test", "0123456789abcdef") { success in
            XCTAssertTrue(success)
            saved.fulfill()
        }
        runtime.unregisterSurface(.popover)
        wait(for: [saved], timeout: 2)
        XCTAssertTrue(runtime.kiwiConfigurationPending)
        XCTAssertEqual(runtime.model.vpsServers.first?.veid, "123")
        XCTAssertEqual(runtime.operations.phase(for: .vpsValidation),
                       .succeeded(message: try XCTUnwrap(runtime.model.settingsMessage)))
        let configured = expectation(description: "First VPS credentials applied")
        let subscription = runtime.kiwi.$configured.filter { $0 }.sink { _ in configured.fulfill() }
        runtime.registerSurface(.settings)
        XCTAssertFalse(runtime.kiwiConfigurationPending)
        wait(for: [configured], timeout: 2)
        subscription.cancel()
        XCTAssertEqual(starts, 2)
        runtime.unregisterSurface(.settings)
    }

    @MainActor
    func testValidationMirrorsLegacyFlagsAndKeepsSeparateErrors() throws {
        let runtime = try makeRuntime()
        let model = runtime.model
        let finished = expectation(description: "KiwiVM probe completed")
        model.onSaveVPS?("123", "Test", "0123456789abcdef") { saved in
            XCTAssertFalse(saved)
            finished.fulfill()
        }
        XCTAssertTrue(model.vpsSaving)
        XCTAssertTrue(runtime.operations.phase(for: .vpsValidation).isRunning)
        model.onSaveClaudeToken?("short") { XCTAssertFalse($0) }
        XCTAssertFalse(model.claudeCredentialValidating)
        let error = try XCTUnwrap(model.settingsMessage)
        XCTAssertEqual(runtime.operations.phase(for: .claudeTokenValidation), .failed(message: error))
        wait(for: [finished], timeout: 2)
        XCTAssertFalse(model.vpsSaving)
        XCTAssertEqual(runtime.operations.phase(for: .vpsValidation),
                       .failed(message: PreviewPopoverController.vpsProbeMessage(.unreachable)))
        XCTAssertEqual(runtime.operations.phase(for: .claudeTokenValidation), .failed(message: error))
    }
}
