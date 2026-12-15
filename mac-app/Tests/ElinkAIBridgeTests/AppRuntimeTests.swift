import Combine
import XCTest
@testable import ElinkAIBridge

final class AppRuntimeTests: XCTestCase {
    private func makeRuntime(kiwiResponse: KiwiVMMonitor.HTTPResult? = nil,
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
        let usage = UsageFetcher(accounts: QuotaConfiguration(invalid: true),
                                 antigravityStatuslinePath: directory.appendingPathComponent("missing").path)
        let updater = UpdateChecker(defaults: defaults)
        updater.setAutomaticallyChecks(false)
        var hooks = AppRuntime.Hooks()
        hooks.refreshPresentation = { _ in }
        hooks.reloadSnapshot = { _ in }
        hooks.pollSessions = { _, completion in completion([]) }
        configure(&hooks)
        let runtime = AppRuntime(
            status: StatusService(usage: usage, store: store, cluster: cluster), usage: usage, cluster: cluster,
            link: LinkMonitor(store: store, nodeID: { "local" }),
            mesh: MeshMonitor(store: store, lighthouseURL: nil),
            kiwi: KiwiVMMonitor(credentials: [], requestHandler: { _ in kiwiResponse }),
            port: 8765, updater: updater, vpsStore: KiwiVMCredentialStore(store: store), hooks: hooks
        )
        runtime.model.deviceConnectionEnabled = false
        runtime.model.agentSessionsEnabled = true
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
        let view = UsagePanelView(model: model, updater: runtime.updater, cluster: runtime.cluster,
                                  mesh: runtime.mesh, kiwi: runtime.kiwi)
        XCTAssertFalse(view.overlayVisible)
        model.showSettings = true
        XCTAssertEqual(model.overlay, .settings)
        model.showMesh = true
        XCTAssertFalse(model.showSettings)
        model.showSettings = false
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
    func testOnlyFirstAndLastSurfaceChangePolling() throws {
        var starts = 0, stops = 0, presentations = 0, reloads = 0
        let runtime = try makeRuntime {
            $0.kiwiStart = { _ in starts += 1 }
            $0.kiwiStop = { _ in stops += 1 }
            $0.refreshPresentation = { _ in presentations += 1 }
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

    @MainActor
    func testBothTimersShareOneScanAndPublishTheSameSessions() throws {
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
