import Combine
import XCTest
@testable import ElinkAIBridge

final class AppRuntimeTests: XCTestCase {
    private let mainSurface = UISurfaceID.mainWindow(UUID())
    private func makeRuntime(kiwiResponse: KiwiVMMonitor.HTTPResult? = nil,
                             kiwi: KiwiVMMonitor? = nil,
                             cloud: CloudIdentity? = nil,
                             cloudAPI: CloudAPI = CloudAPI(),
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
        let credentials = ClusterCredentials(
            nodeID: "local", nodeName: "Test Mac", clusterID: nil, clusterSecret: nil, timezone: nil, cloud: cloud)
        if cloud != nil { XCTAssertTrue(store.saveClusterCredentialsData(try ClusterCrypto.encoder.encode(credentials))) }
        let cluster = ClusterManager(store: store, credentials: credentials, cloudAPI: cloudAPI)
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
            kiwi: kiwi ?? KiwiVMMonitor(credentials: [], requestHandler: { _ in kiwiResponse }),
            port: 8765, updater: updater, vpsStore: KiwiVMCredentialStore(store: store),
            sessionMonitor: sessionMonitor, hooks: hooks
        )
        runtime.operations.successAutoDismissDelay = nil
        return runtime
    }

    private func session(_ id: String) -> AgentSession {
        AgentSession(id: id, kind: .claude, title: "Project", snippet: "", model: "Claude",
                     lastModified: Date(), isLive: true)
    }

    @MainActor
    func testDeviceReportedErrorTracksPollingIndependentlyOfActionFailure() throws {
        let runtime = try makeRuntime { $0.deviceConnectionEnabled = { true } }
        let model = runtime.model
        let failed = try DeviceInfo(json: ["device_type": "elink-agent", "stale": false,
                                           "content": "monitor", "error": "Display busy"])
        runtime.operations.fail(.deviceAction, message: "HTTP 500")
        runtime.applyDeviceInfo(.success(failed))
        XCTAssertEqual(model.deviceReportedError, AppRuntime.deviceSummary(failed))
        XCTAssertTrue(model.deviceReportedError?.contains("Display busy") == true)
        XCTAssertEqual(model.deviceBadge, tr("送屏异常", "Error"))
        XCTAssertFalse(model.deviceHealthy)
        for error in ["", "  \n"] {
            let clean = try DeviceInfo(json: ["device_type": "elink-agent", "stale": false, "error": error])
            runtime.applyDeviceInfo(.success(clean))
            XCTAssertNil(model.deviceReportedError)
            XCTAssertEqual(model.deviceBadge, tr("在线", "Online"))
            XCTAssertTrue(model.deviceHealthy)
            XCTAssertEqual(runtime.operations.phase(for: .deviceAction), .failed(message: "HTTP 500"))
        }
        runtime.applyDeviceInfo(.success(failed))
        runtime.applyDeviceInfo(.failure(BridgeError.message("offline")))
        XCTAssertNil(model.deviceReportedError)
        XCTAssertFalse(model.deviceHealthy)
        XCTAssertEqual(runtime.operations.phase(for: .deviceAction), .failed(message: "HTTP 500"))
        runtime.applyDeviceInfo(.success(failed))
        model.onSetDeviceConnectionEnabled?(false)
        XCTAssertNil(model.deviceReportedError)
    }

    @MainActor
    func testClosingPopoverPreservesQueuedMainWindowInspection() throws {
        let started = expectation(description: "inspection queue busy")
        let release = DispatchSemaphore(value: 0)
        let monitor = AgentSessionMonitor { session in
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
        defer { runtime.unregisterSurface(.mainWindow(window)) }
        let delivered = expectation(description: "main window inspection delivered")
        monitor.inspect(session: session("blocking")) { _ in }
        wait(for: [started], timeout: 3)
        runtime.model.onInspectSession?(session("window"), window) { _ in delivered.fulfill() }
        runtime.unregisterSurface(.popover)
        release.signal()
        wait(for: [delivered], timeout: 3)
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
        runtime.registerSurface(mainSurface)
        XCTAssertNil(runtime.kiwi.updatedAt)
        XCTAssertEqual(refreshes, 1)
        runtime.unregisterSurface(.popover)
        runtime.unregisterSurface(mainSurface)
        runtime.registerSurface(.popover)
        XCTAssertEqual(refreshes, 2)
        runtime.unregisterSurface(.popover)
    }

    @MainActor
    func testSecondSurfacePreservesDraftsAndScopedFeedback() throws {
        let runtime = try makeRuntime()
        let model = runtime.model
        runtime.registerSurface(.popover)
        model.deviceHost = "draft.local:9999"
        model.lighthouseURL = "https://draft.invalid"
        runtime.operations.fail(.vpsValidation, message: "editing")
        runtime.registerSurface(mainSurface)
        XCTAssertEqual(model.deviceHost, "draft.local:9999")
        XCTAssertEqual(model.lighthouseURL, "https://draft.invalid")
        XCTAssertEqual(runtime.operations.phase(for: .vpsValidation), .failed(message: "editing"))
        runtime.unregisterSurface(.popover)
        runtime.unregisterSurface(mainSurface)
        runtime.registerSurface(.popover)
        XCTAssertEqual(model.deviceHost, DeviceClient.host)
        XCTAssertEqual(model.lighthouseURL, MeshMonitor.lighthouse)
        XCTAssertEqual(runtime.operations.phase(for: .vpsValidation), .failed(message: "editing"))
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
                finish("paired.local")
                return CancellableOperation()
            }
        }
        let model = runtime.model
        runtime.registerSurface(mainSurface)
        defer { runtime.unregisterSurface(mainSurface) }
        runtime.isSettingsWindowOpen = { true }
        func restoreAfterDiscovery(_ host: String) {
            runtime.unregisterSurface(mainSurface)
            DeviceClient.host = host
            runtime.registerSurface(mainSurface)
        }

        model.lighthouseURL = "https://draft.invalid"
        runtime.operations.fail(.vpsValidation, message: "editing")
        restoreAfterDiscovery("discovered.local")
        XCTAssertEqual(model.deviceHost, "discovered.local")
        XCTAssertEqual(model.lighthouseURL, "https://draft.invalid")
        XCTAssertEqual(runtime.operations.phase(for: .vpsValidation), .failed(message: "editing"))

        model.deviceHost = "draft.local"
        restoreAfterDiscovery("changed.local")
        XCTAssertEqual(model.deviceHost, "draft.local")

        model.onSaveHost?(model.deviceHost)
        restoreAfterDiscovery("after-save.local")
        XCTAssertEqual(model.deviceHost, "after-save.local")

        runtime.operations.fail(.deviceAction, message: "offline")
        model.deviceReportedError = "Display busy"
        model.onAutoPair?()
        XCTAssertEqual(model.deviceHost, "paired.local")
        XCTAssertEqual(runtime.operations.phase(for: .deviceAction), .idle)
        XCTAssertNil(model.deviceReportedError)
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
        runtime.unregisterSurface(mainSurface)
        XCTAssertEqual(presentations, 1)
        XCTAssertEqual(reloads, 1)
        runtime.registerSurface(window)
        XCTAssertEqual(runtime.activeSurfaces, [.popover, window])
        XCTAssertEqual(presentations, 2)
        XCTAssertEqual(reloads, 2)
        runtime.unregisterSurface(.popover)
        XCTAssertEqual(runtime.activeSurfaces, [window])
        XCTAssertTrue(timer === runtime.uiPollTimer)
        XCTAssertTrue(timer.isValid)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(stops, 0)

        runtime.unregisterSurface(window)
        runtime.unregisterSurface(window)
        runtime.unregisterSurface(mainSurface)
        XCTAssertTrue(runtime.activeSurfaces.isEmpty)
        XCTAssertFalse(timer.isValid)
        XCTAssertNil(runtime.uiPollTimer)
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
        timer.fire()
        AgentSessionMonitor.isEnabled = false
        timer.fire()
        XCTAssertFalse(model.agentSessionsEnabled)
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
        timer.fire()
        AgentSessionMonitor.isEnabled = false
        finish?([live])
        XCTAssertTrue(model.agentSessions.isEmpty)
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
    func testNewSessionActivitySyncsSoonWithoutShowingProgress() async throws {
        enableSessionsForTest()
        let account = CloudSession(email: "test@example.com", token: "test", secret: .generate(timezone: "UTC"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        CloudAPIStub.handler = { _ in
            (200, #"{"records":[],"cursor":0,"has_more":false,"supported_streams":["sessions","history"]}"#)
        }
        defer { CloudAPIStub.handler = nil }
        var current = [session("before")]
        let runtime = try makeRuntime(cloud: .active(account), cloudAPI: CloudAPI(session: URLSession(configuration: config))) {
            $0.pollSessions = { _, completion in completion(current) }
        }
        let cloud = runtime.cluster.cloud
        cloud.setSessionSyncEnabled(true)
        @MainActor func synced(after date: Date?) async throws -> Date? {
            for _ in 0..<100 where cloud.lastSync == date { try await Task.sleep(nanoseconds: 100_000_000) }
            return cloud.lastSync
        }
        let first = try await synced(after: nil)
        XCTAssertNotNil(first)
        // 记下时间后还要查一次设备列表，那时仍显示“同步中”，等它结束再开始观察
        for _ in 0..<100 where cloud.syncing { try await Task.sleep(nanoseconds: 20_000_000) }

        var shown = false
        let observer = cloud.$syncing.sink { shown = shown || $0 }
        defer { observer.cancel() }
        current = [session("before"), session("after")]
        runtime.startBackgroundSessionPolling()
        let second = try await synced(after: first)
        XCTAssertNotEqual(second, first)
        XCTAssertFalse(shown)
    }

    @MainActor
    func testCloudSessionsMergeOnlyInUIAndDisappearOnLogout() async throws {
        enableSessionsForTest()
        let account = CloudSession(email: "test@example.com", token: "test", secret: .generate(timezone: "UTC"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        let local = session("/same/path")
        let runtime = try makeRuntime(cloud: .active(account), cloudAPI: CloudAPI(session: URLSession(configuration: config))) {
            $0.pollSessions = { _, completion in completion([local]) }
        }
        let cloud = runtime.cluster.cloud
        let remote = ClusterSessionSnapshot(nodeID: "other", nodeName: "Mini", slot: 0, observedAt: Date(),
                                            session: SyncedSession(local, parentID: nil))
        let record = try CloudSync.Payload.session(snapshot: remote).seal(AccountCrypto.RecordCipher(account.secret))
        let response = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        CloudAPIStub.handler = { request in
            if request.url?.path == "/v1/sync" {
                let body = try CloudAPIStub.body(request)
                guard let streams = body["streams"] as? [String], streams.contains("sessions") else {
                    return (200, #"{"records":[],"cursor":0,"has_more":false}"#)
                }
                XCTAssertEqual(streams, ["sessions", "servers"])
                return (200, #"{"records":[\#(response)],"cursor":1,"has_more":false,"supported_streams":["sessions"]}"#)
            }
            if request.url?.path == "/v1/sync/streams" { return (413, "") }
            return request.httpMethod == "DELETE" ? (204, "") : (200, #"{"devices":[]}"#)
        }
        defer { CloudAPIStub.handler = nil }
        runtime.startBackgroundSessionPolling()
        XCTAssertFalse(cloud.sessionSyncEnabled)
        XCTAssertNil(cloud.localSessions)
        let initial = await cloud.syncNow()
        XCTAssertTrue(initial)
        XCTAssertTrue(cloud.remoteSessions.isEmpty)
        cloud.setSessionSyncEnabled(true)
        runtime.backgroundSessionTimer?.fire()
        let synced = await cloud.syncNow()
        XCTAssertTrue(synced)
        XCTAssertNotNil(cloud.sessionSyncWarning)
        XCTAssertNil(cloud.syncErrorMessage)
        XCTAssertNotNil(cloud.lastSync)
        runtime.backgroundSessionTimer?.fire()
        let rows = runtime.model.agentSessions
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
        XCTAssertEqual(rows.first(where: \.isRemote)?.deviceLabel, "Mini")
        XCTAssertEqual(rows.first { !$0.isRemote }?.deviceLabel, tr("本机", "This Mac"))
        XCTAssertEqual(cloud.localSessions?.map(\.id), [local.id])
        XCTAssertEqual(runtime.status.applyingQuota(to: BridgeSnapshot()).currentSessions.count, 1)
        cloud.setSessionSyncEnabled(false)
        XCTAssertEqual(runtime.model.agentSessions.map(\.id), [local.id])
        XCTAssertTrue(cloud.remoteSessions.isEmpty)
        XCTAssertNil(cloud.sessionSyncWarning)
        let signedOut = await cloud.logout()
        XCTAssertTrue(signedOut)
        XCTAssertEqual(runtime.model.agentSessions.map(\.id), [local.id])
        XCTAssertTrue(cloud.remoteSessions.isEmpty)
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
                       .failed(message: tr("请修正 accounts.json 配置并重启 Elink AI",
                                           "Fix accounts.json and restart Elink AI"), retryable: false))
        runtime.operations.retry(.usageRefresh)
        XCTAssertFalse(runtime.model.refreshingUsage)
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
                       .failed(message: tr("请修正 accounts.json 配置并重启 Elink AI",
                                           "Fix accounts.json and restart Elink AI"), retryable: false))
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
        XCTAssertEqual(runtime.operations.phase(for: .usageRefresh), .failed(message: error, retryable: true))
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
        XCTAssertEqual(runtime.operations.phase(for: .usageRefresh), .failed(message: error, retryable: true))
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
        func refresh(retry: Bool = false) -> AsyncOperationPhase {
            let done = expectation(description: "Usage refresh finished")
            finished = done
            if retry { runtime.operations.retry(.usageRefresh) } else { runtime.model.onRefreshAll?() }
            wait(for: [done], timeout: 2)
            return runtime.operations.phase(for: .usageRefresh)
        }
        guard case .failed = refresh() else { return XCTFail("All configured accounts failed") }
        XCTAssertNil(usage.gemini.error)
        XCTAssertNil(usage.gemini.fetchedAt)
        try Data(#"{"claudeAiOauth":{"accessToken":"valid"}}"#.utf8).write(to: path)
        XCTAssertEqual(refresh(retry: true), .succeeded(message: tr("用量刷新完成", "Usage refresh complete")))
        XCTAssertEqual(usage.accounts(for: "claude")?.last?.usage.primary.percent, 20)
        let failure = refresh()
        let cached = try XCTUnwrap(usage.accounts(for: "claude")?.last?.usage)
        XCTAssertTrue(cached.isCached)
        XCTAssertEqual(failure, .failed(message: try XCTUnwrap(cached.error), retryable: true))
    }

    @MainActor
    func testDisabledAutoPairCannotUpdateNewPairingOrRestoreProgress() throws {
        var attempts: [(progress: (String) -> Void, finish: (String?) -> Void)] = []
        let runtime = try makeRuntime {
            $0.autoPair = { progress, finish in attempts.append((progress, finish)); return CancellableOperation() }
        }
        let model = runtime.model
        model.onSetDeviceConnectionEnabled?(true)
        model.onAutoPair?()
        let old = try XCTUnwrap(attempts.first)
        model.onSetDeviceConnectionEnabled?(false)
        old.progress("stale")
        XCTAssertEqual(runtime.operations.phase(for: .deviceAutoPair), .idle)
        XCTAssertFalse(runtime.operations.isDeviceBusy)

        model.onSetDeviceConnectionEnabled?(true)
        model.onAutoPair?()
        let current = try XCTUnwrap(attempts.last)
        model.onAutoPair?()
        XCTAssertEqual(attempts.count, 2)
        model.deviceHost = "draft.local"
        current.progress("current")
        old.progress("stale")
        old.finish("old.local")
        XCTAssertTrue(runtime.operations.isDeviceBusy)
        XCTAssertEqual(model.deviceHost, "draft.local")
        XCTAssertEqual(runtime.operations.phase(for: .deviceAutoPair), .running(message: "current", cancellable: true))
        current.finish(nil)
        XCTAssertFalse(runtime.operations.isDeviceBusy)
        let failure = runtime.operations.phase(for: .deviceAutoPair)
        guard case .failed(_, true) = failure else { return XCTFail("Expected retryable pairing") }
        current.progress("late")
        XCTAssertEqual(runtime.operations.phase(for: .deviceAutoPair), failure)
    }

    @MainActor
    func testCopyBridgeAddressUsesCurrentLANAddressAndSkipsCopyWhenOffline() throws {
        var ip: String? = "192.168.1.10"
        var copied: [String] = []
        let runtime = try makeRuntime {
            $0.localIPv4 = { ip }
            $0.copyToPasteboard = { copied.append($0) }
        }
        runtime.registerSurface(mainSurface)
        defer { runtime.unregisterSurface(mainSurface) }
        let model = runtime.model
        XCTAssertEqual(model.bridgeAddress, "http://192.168.1.10:8765/v1/status")

        ip = "192.168.2.20"
        model.onCopyBridgeAddress?()
        let base = "http://192.168.2.20:8765"
        XCTAssertEqual(copied, [base])
        XCTAssertEqual(model.bridgeAddress, "\(base)/v1/status")
        XCTAssertEqual(runtime.operations.phase(for: .bridgeAddress),
                       .succeeded(message: tr("已复制桥接地址：\(base)", "Copied bridge address: \(base)")))

        ip = nil
        model.onCopyBridgeAddress?()
        XCTAssertEqual(copied, [base])
        XCTAssertEqual(model.bridgeAddress, "http://127.0.0.1:8765/v1/status")
        XCTAssertEqual(runtime.operations.phase(for: .bridgeAddress), .failed(message: tr("未找到局域网地址，请连接局域网后重试",
                                                 "No LAN IPv4 address found; connect to your LAN and try again")))
    }

    @MainActor
    func testSavingHostSupersedesPairing() throws {
        let previous = UserDefaults.standard.object(forKey: "elink_device_host")
        defer { UserDefaults.standard.set(previous, forKey: "elink_device_host") }
        let pairing = CancellableOperation()
        var late: ((String?) -> Void)?
        let runtime = try makeRuntime {
            $0.deviceConnectionEnabled = { true }
            $0.autoPair = { _, finish in late = finish; return pairing }
        }
        runtime.model.onAutoPair?()
        runtime.model.onSaveHost?("manual.local")
        XCTAssertEqual(runtime.operations.phase(for: .deviceAutoPair), .idle)
        XCTAssertTrue(pairing.isCancelled)
        try XCTUnwrap(late)("stale.local")
        XCTAssertEqual(DeviceClient.host, "manual.local")
        XCTAssertEqual(runtime.model.deviceHost, "manual.local")
        XCTAssertEqual(runtime.operations.phase(for: .deviceAutoPair), .idle)
    }

    @MainActor
    func testSavingNewHostClearsDeviceErrorsAndIgnoresLateModeFailure() throws {
        let previous = UserDefaults.standard.object(forKey: "elink_device_host")
        defer { UserDefaults.standard.set(previous, forKey: "elink_device_host") }
        DeviceClient.host = "first.local"
        var finish: ((Error?) -> Void)?
        let runtime = try makeRuntime {
            $0.deviceConnectionEnabled = { true }
            $0.setMode = { _, completion in finish = completion; return CancellableOperation() }
        }
        let model = runtime.model
        model.onSetMode?("codex")
        try XCTUnwrap(finish)(BridgeError.message("offline"))
        let info = try DeviceInfo(json: ["device_type": "elink-agent", "error": "Display busy"])
        runtime.applyDeviceInfo(.success(info))
        guard case .failed(_, true) = runtime.operations.phase(for: .deviceAction) else { return XCTFail() }
        XCTAssertNotNil(model.deviceReportedError)

        model.onSaveHost?("second.local")
        let saved = AsyncOperationPhase.succeeded(message: tr("地址已保存", "Address saved"))
        XCTAssertEqual(runtime.operations.phase(for: .deviceAction), saved)
        XCTAssertNil(model.deviceReportedError)
        model.onSetMode?("claude")
        let late = try XCTUnwrap(finish)
        XCTAssertTrue(runtime.operations.isDeviceBusy)
        model.onSaveHost?("third.local")
        XCTAssertFalse(runtime.operations.isDeviceBusy)
        late(BridgeError.message("late"))
        XCTAssertEqual(runtime.operations.phase(for: .deviceAction), saved)
        model.onSetMode?("gemini")
        XCTAssertEqual(model.mode, "gemini")
    }

    @MainActor
    func testBackgroundHostChangeInvalidatesDeviceRetryAndPreservesDraft() throws {
        let previous = UserDefaults.standard.object(forKey: "elink_device_host")
        defer { UserDefaults.standard.set(previous, forKey: "elink_device_host") }
        DeviceClient.host = "first.local"
        var targets: [String] = []
        let runtime = try makeRuntime {
            $0.deviceConnectionEnabled = { true }
            $0.refreshDevice = { _, finish in
                targets.append(DeviceClient.host)
                finish(BridgeError.message("offline"))
                return .noop
            }
        }
        runtime.registerSurface(mainSurface)
        defer { runtime.unregisterSurface(mainSurface) }
        runtime.isSettingsWindowOpen = { true }
        let model = runtime.model
        model.onDeviceRefresh?("smart")
        guard case .failed(_, true) = runtime.operations.phase(for: .deviceAction) else { return XCTFail() }
        DeviceClient.host = "second.local"
        runtime.operations.retry(.deviceAction)
        XCTAssertEqual(targets, ["first.local"])
        XCTAssertEqual(runtime.operations.phase(for: .deviceAction), .idle)
        runtime.uiPollTimer?.fire()
        XCTAssertEqual(model.deviceHost, "second.local")

        model.deviceHost = "draft.local"
        model.onDeviceRefresh?("smart")
        model.deviceReportedError = "offline"
        DeviceClient.host = "third.local"
        runtime.uiPollTimer?.fire()
        XCTAssertEqual(model.deviceHost, "draft.local")
        XCTAssertNil(model.deviceReportedError)
        XCTAssertEqual(runtime.operations.phase(for: .deviceAction), .idle)
        runtime.operations.retry(.deviceAction)
        XCTAssertEqual(targets, ["first.local", "second.local"])
    }

    @MainActor
    func testActionStartedAfterBackgroundHostChangeSurvivesPolling() throws {
        let previous = UserDefaults.standard.object(forKey: "elink_device_host")
        defer { UserDefaults.standard.set(previous, forKey: "elink_device_host") }
        DeviceClient.host = "first.local"
        let request = CancellableOperation()
        var finish: ((Error?) -> Void)?
        let runtime = try makeRuntime {
            $0.deviceConnectionEnabled = { true }
            $0.refreshDevice = { _, completion in
                XCTAssertEqual(DeviceClient.host, "second.local")
                finish = completion
                return request
            }
        }
        runtime.registerSurface(mainSurface)
        defer { runtime.unregisterSurface(mainSurface) }
        runtime.model.deviceHost = "draft.local"
        DeviceClient.host = "second.local"
        runtime.model.onDeviceRefresh?("smart")
        runtime.uiPollTimer?.fire()
        XCTAssertFalse(request.isCancelled)
        XCTAssertTrue(runtime.operations.isRunning(.deviceAction))
        XCTAssertEqual(runtime.model.deviceHost, "draft.local")

        try XCTUnwrap(finish)(BridgeError.message("offline"))
        runtime.uiPollTimer?.fire()
        guard case let .failed(message, true) = runtime.operations.phase(for: .deviceAction) else { return XCTFail() }
        XCTAssertTrue(message.contains("offline"))
    }

    @MainActor
    func testFailedModeChangeRestoresConfirmedModeAndRetryClearsError() throws {
        var finish: ((Error?) -> Void)?
        let runtime = try makeRuntime {
            $0.deviceConnectionEnabled = { true }
            $0.setMode = { _, completion in finish = completion; return CancellableOperation() }
        }
        let model = runtime.model
        model.mode = "claude"
        model.onSetMode?("codex")
        XCTAssertEqual(model.mode, "codex")
        model.onSetMode?("gemini")
        XCTAssertEqual(model.mode, "codex")
        try XCTUnwrap(finish)(BridgeError.message("offline"))
        XCTAssertEqual(model.mode, "claude")
        guard case let .failed(message, true) = runtime.operations.phase(for: .deviceAction) else { return XCTFail() }
        XCTAssertTrue(message.contains("offline"))

        model.onSetMode?("gemini")
        XCTAssertTrue(runtime.operations.isRunning(.deviceAction))
        try XCTUnwrap(finish)(nil)
        guard case .succeeded = runtime.operations.phase(for: .deviceAction) else { return XCTFail() }
        XCTAssertEqual(model.mode, "gemini")
        model.onSetMode?("claude")
        try XCTUnwrap(finish)(BridgeError.message("offline"))
        model.onSetDeviceConnectionEnabled?(false)
        XCTAssertEqual(runtime.operations.phase(for: .deviceAction), .idle)
        model.onSetMode?("codex")
        XCTAssertEqual(model.mode, "gemini")
    }

    @MainActor
    func testSupersededBridgeResponseCannotOverwriteDeviceAction() throws {
        var bridges: [(Error?) -> Void] = []
        var finishMode: ((Error?) -> Void)?
        let runtime = try makeRuntime {
            $0.setBridge = { _, completion in bridges.append(completion); return CancellableOperation() }
            $0.setMode = { _, completion in finishMode = completion; return CancellableOperation() }
        }
        let model = runtime.model
        model.deviceConnectionEnabled = true
        model.onPointHere?()
        runtime.operations.cancel(.deviceAction)
        model.onPointHere?()
        runtime.operations.cancel(.deviceAction)
        model.onSetMode?("codex")
        let running = runtime.operations.phase(for: .deviceAction)
        XCTAssertTrue(running.isRunning)
        try XCTUnwrap(bridges.first)(nil)
        XCTAssertEqual(runtime.operations.phase(for: .deviceAction), running)
        try XCTUnwrap(finishMode)(BridgeError.message("offline"))
        let failed = runtime.operations.phase(for: .deviceAction)
        guard case .failed(_, true) = failed else { return XCTFail() }
        try XCTUnwrap(bridges.last)(nil)
        XCTAssertEqual(runtime.operations.phase(for: .deviceAction), failed)
        XCTAssertFalse(runtime.operations.isDeviceBusy)
    }

    @MainActor
    func testCrossWindowRenameAndRemovalPreserveVPSValidation() throws {
        let response = KiwiVMMonitor.HTTPResult(data: Data(#"{"plan":"test"}"#.utf8), status: 200)
        let runtime = try makeRuntime(kiwiResponse: response)
        let model = runtime.model
        let seeded = expectation(description: "Existing server saved")
        model.onSaveVPS?("123", "First", "0123456789abcdef") { success in
            XCTAssertTrue(success)
            seeded.fulfill()
        }
        wait(for: [seeded], timeout: 2)
        let saved = expectation(description: "Active validation completed")
        model.onSaveVPS?("456", "Second", "0123456789abcdef") { success in
            XCTAssertTrue(success)
            XCTAssertFalse(model.vpsSaving)
            saved.fulfill()
        }
        let running = runtime.operations.phase(for: .vpsValidation)
        guard case .running(_, _, true) = running else { return XCTFail() }
        model.onRenameVPS?("123", "Renamed")
        XCTAssertEqual(model.vpsServers.first?.label, "Renamed")
        XCTAssertEqual(runtime.operations.phase(for: .vpsValidation), running)
        model.onRemoveVPS?("123")
        XCTAssertTrue(model.vpsServers.isEmpty)
        XCTAssertEqual(runtime.operations.phase(for: .vpsValidation), running)
        XCTAssertTrue(model.vpsSaving)
        wait(for: [saved], timeout: 2)
        XCTAssertFalse(model.vpsSaving)
        XCTAssertEqual(model.vpsServers.first?.veid, "456")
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
                       .succeeded(message: tr("Test 已验证并保存", "Test validated and saved")))
        let configured = expectation(description: "First VPS credentials applied")
        let subscription = runtime.kiwi.$configured.filter { $0 }.sink { _ in configured.fulfill() }
        runtime.registerSurface(mainSurface)
        XCTAssertFalse(runtime.kiwiConfigurationPending)
        wait(for: [configured], timeout: 2)
        subscription.cancel()
        XCTAssertEqual(starts, 2)
        runtime.unregisterSurface(mainSurface)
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
        let error = tr("Claude token 格式无效", "Invalid Claude token")
        XCTAssertEqual(runtime.operations.phase(for: .claudeTokenValidation), .failed(message: error))
        wait(for: [finished], timeout: 2)
        XCTAssertFalse(model.vpsSaving)
        XCTAssertEqual(runtime.operations.phase(for: .vpsValidation),
                       .failed(message: PreviewPopoverController.vpsProbeMessage(.unreachable), retryable: true))
        XCTAssertEqual(runtime.operations.phase(for: .claudeTokenValidation), .failed(message: error))
    }

    @MainActor
    func testDeviceCancellationAndRetriesPreserveArguments() throws {
        let previous = UserDefaults.standard.object(forKey: "elink_device_host")
        defer { UserDefaults.standard.set(previous, forKey: "elink_device_host") }
        var modes: [String] = []
        var callbacks: [(Error?) -> Void] = []
        var attempts = 0
        let first = CancellableOperation()
        let runtime = try makeRuntime {
            $0.deviceConnectionEnabled = { true }
            $0.setMode = { mode, finish in
                modes.append(mode)
                callbacks.append(finish)
                return modes.count == 1 ? first : CancellableOperation()
            }
            $0.autoPair = { _, finish in
                attempts += 1
                finish(attempts == 1 ? nil : "paired.local")
                return CancellableOperation()
            }
        }
        let ops = runtime.operations
        runtime.model.onSetMode?("codex")
        ops.cancel(.deviceAction)
        XCTAssertTrue(first.isCancelled)
        XCTAssertEqual(runtime.model.mode, "dashboard")
        XCTAssertEqual(ops.phase(for: .deviceAction), .idle)
        runtime.model.onSetMode?("claude")
        callbacks[0](nil)
        XCTAssertTrue(ops.isDeviceBusy)
        callbacks[1](BridgeError.message("offline"))
        guard case .failed(_, true) = ops.phase(for: .deviceAction) else { return XCTFail() }
        ops.retry(.deviceAction)
        XCTAssertEqual(modes, ["codex", "claude", "claude"])
        callbacks[2](nil)
        guard case .succeeded = ops.phase(for: .deviceAction) else { return XCTFail() }
        XCTAssertEqual(runtime.model.mode, "claude")
        runtime.model.onAutoPair?()
        guard case .failed(_, true) = ops.phase(for: .deviceAutoPair) else { return XCTFail() }
        ops.retry(.deviceAutoPair)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(DeviceClient.host, "paired.local")
        guard case .succeeded = ops.phase(for: .deviceAutoPair) else { return XCTFail() }
    }

    @MainActor
    func testValidationCancellationIgnoresLateResultsAndAllowsDeviceAction() throws {
        let started = expectation(description: "Probe started")
        let gate = DispatchSemaphore(value: 0)
        let claude = CancellableOperation()
        var finish: ((Result<ProviderUsage, UsageFetcher.ClaudeTokenValidationError>) -> Void)?
        let kiwi = KiwiVMMonitor(credentials: []) { request in
            if request.url?.absoluteString.contains("veid=123") == true {
                started.fulfill()
                gate.wait()
                return .init(data: Data(#"{"plan":"test"}"#.utf8), status: 200)
            }
            return nil
        }
        let runtime = try makeRuntime(kiwi: kiwi) {
            $0.validateClaudeToken = { _, reply in finish = reply; return claude }
            $0.saveClaudeToken = { _ in XCTFail("Cancelled token saved") }
            $0.deviceConnectionEnabled = { true }
            $0.refreshDevice = { _, _ in CancellableOperation() }
        }
        let model = runtime.model
        model.onSaveClaudeToken?("sk-ant-oat01-long-lived-token") { _ in XCTFail("Late token callback") }
        model.onSaveVPS?("123", "Test", "0123456789abcdef") { _ in XCTFail("Late VPS callback") }
        wait(for: [started], timeout: 2)
        XCTAssertTrue(model.claudeCredentialValidating && model.vpsSaving)
        model.onDeviceRefresh?("smart")
        XCTAssertTrue(runtime.operations.isDeviceBusy)
        runtime.operations.cancel(.claudeTokenValidation)
        runtime.operations.cancel(.vpsValidation)
        gate.signal()
        XCTAssertTrue(claude.isCancelled)
        try XCTUnwrap(finish)(.success(ProviderUsage()))
        let drained = expectation(description: "Serial probe queue drained")
        runtime.kiwi.probe(credential: .init(veid: "456", label: "Other", apiKey: "0123456789abcdef")) { _ in
            drained.fulfill()
        }
        wait(for: [drained], timeout: 2)
        XCTAssertFalse(model.claudeCredentialValidating)
        XCTAssertFalse(model.vpsSaving)
        XCTAssertTrue(runtime.kiwi.servers.isEmpty)
        XCTAssertTrue(model.vpsServers.isEmpty)
        XCTAssertEqual(runtime.operations.phase(for: .claudeTokenValidation), .idle)
        XCTAssertEqual(runtime.operations.phase(for: .vpsValidation), .idle)
        XCTAssertTrue(runtime.operations.isDeviceBusy)
    }

    @MainActor
    func testValidationRetriesOnlySaveSuccessfulAttempt() throws {
        var tokens: [String] = []
        var saved: [String] = []
        var requests: [URLRequest] = []
        let kiwi = KiwiVMMonitor(credentials: []) { request in
            requests.append(request)
            return requests.count == 1 ? nil : .init(data: Data(#"{"plan":"test"}"#.utf8), status: 200)
        }
        let runtime = try makeRuntime(kiwi: kiwi) {
            $0.validateClaudeToken = { token, finish in
                tokens.append(token)
                finish(tokens.count == 1 ? .failure(.requestFailed) : .success(ProviderUsage()))
                return CancellableOperation()
            }
            $0.saveClaudeToken = { saved.append($0) }
        }
        let ops = runtime.operations
        let token = "sk-ant-oat01-long-lived-token"
        var tokenResults: [Bool] = []
        runtime.model.onSaveClaudeToken?(token) { tokenResults.append($0) }
        guard case .failed(_, true) = ops.phase(for: .claudeTokenValidation) else { return XCTFail() }
        XCTAssertTrue(saved.isEmpty)
        ops.retry(.claudeTokenValidation)
        XCTAssertEqual(tokens, [token, token])
        XCTAssertEqual(saved, [token])
        XCTAssertEqual(tokenResults, [false, true])
        guard case .succeeded = ops.phase(for: .claudeTokenValidation) else { return XCTFail() }

        let rejected = expectation(description: "Probe failed")
        let accepted = expectation(description: "Probe retried")
        runtime.model.onSaveVPS?("123", "Test", "0123456789abcdef") { success in
            (success ? accepted : rejected).fulfill()
        }
        wait(for: [rejected], timeout: 2)
        XCTAssertTrue(runtime.model.vpsServers.isEmpty)
        guard case .failed(_, true) = ops.phase(for: .vpsValidation) else { return XCTFail() }
        ops.retry(.vpsValidation)
        wait(for: [accepted], timeout: 2)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first, requests.last)
        XCTAssertEqual(runtime.model.vpsServers.first?.label, "Test")
        guard case .succeeded = ops.phase(for: .vpsValidation) else { return XCTFail() }
    }

    @MainActor
    private func makeCloudRuntime() throws -> AppRuntime {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        let session = CloudSession(email: "test@example.com", token: "test",
                                   secret: .generate(timezone: TimeZone.current.identifier))
        addTeardownBlock { CloudAPIStub.handler = nil }
        return try makeRuntime(cloud: .active(session), cloudAPI: CloudAPI(session: URLSession(configuration: config)))
    }

    @MainActor
    func testSuccessfulSyncPreservesConcurrentLogoutFailure() async throws {
        let started = expectation(description: "Sync request in flight")
        var pending: OperationURLProtocol?
        let session = OperationURLProtocol.session(for: self) { stub in
            if stub.request.url?.path == "/v1/sync" {
                pending = stub
                started.fulfill()
            } else if stub.request.httpMethod == "DELETE" {
                stub.client?.urlProtocol(stub, didFailWithError: URLError(.notConnectedToInternet))
            } else {
                stub.respond(Data(#"{"devices":[]}"#.utf8))
            }
        }
        let account = CloudSession(email: "test@example.com", token: "test",
                                   secret: .generate(timezone: TimeZone.current.identifier))
        let runtime = try makeRuntime(cloud: .active(account), cloudAPI: CloudAPI(session: session))
        let cloud = runtime.cluster.cloud
        let sync = Task { await cloud.syncNow() }
        await fulfillment(of: [started], timeout: 3)
        let loggedOut = await cloud.logout()
        XCTAssertFalse(loggedOut)
        XCTAssertTrue(cloud.syncing)
        let error = try XCTUnwrap(cloud.accountErrorMessage)
        try XCTUnwrap(pending).respond(Data(#"{"records":[],"cursor":0,"has_more":false}"#.utf8))
        let synced = await sync.value
        XCTAssertTrue(synced)
        XCTAssertNil(cloud.syncErrorMessage)
        XCTAssertEqual(cloud.accountErrorMessage, error)
        XCTAssertEqual(runtime.operations.phase(for: .cloudSync), .failed(message: error))
    }

    @MainActor
    func testDeviceListRefreshPreservesCloudSyncFailureAndDismissal() async throws {
        let runtime = try makeCloudRuntime()
        let cloud = runtime.cluster.cloud
        let ops = runtime.operations
        CloudAPIStub.handler = { _ in throw URLError(.notConnectedToInternet) }
        await cloud.syncNow()
        let failure = ops.phase(for: .cloudSync)
        guard case let .failed(message, true) = failure else { return XCTFail() }

        let offline = await cloud.refreshDevices()
        XCTAssertFalse(offline)
        XCTAssertEqual(ops.phase(for: .cloudSync), failure)
        CloudAPIStub.handler = { _ in (200, #"{"devices":[]}"#) }
        let refreshed = await cloud.refreshDevices()
        XCTAssertTrue(refreshed)
        XCTAssertEqual(cloud.errorMessage, message)
        XCTAssertEqual(ops.phase(for: .cloudSync), failure)

        ops.dismiss(.cloudSync)
        await cloud.refreshDevices()
        XCTAssertEqual(ops.phase(for: .cloudSync), .idle)
        XCTAssertEqual(cloud.errorMessage, message)

        CloudAPIStub.handler = { _ in (401, "{}") }
        await cloud.refreshDevices()
        XCTAssertTrue(cloud.needsLogin)
        XCTAssertNil(cloud.syncErrorMessage)
        guard case .failed(_, false) = ops.phase(for: .cloudSync) else { return XCTFail() }
    }

    @MainActor
    func testCloudSyncFailureRetriesOnlyCloudOperation() async throws {
        let runtime = try makeCloudRuntime()
        let ops = runtime.operations
        ops.start(.claudeTokenValidation, message: "Claude")
        CloudAPIStub.handler = { _ in throw URLError(.notConnectedToInternet) }
        await runtime.cluster.cloud.syncNow()
        await runtime.cluster.cloud.refreshDevices()
        XCTAssertTrue(runtime.cluster.cloud.lastErrorWasSync)
        guard case .failed(_, true) = ops.phase(for: .cloudSync) else { return XCTFail() }
        CloudAPIStub.handler = { request in
            if request.url?.path == "/v1/sync" {
                return (200, #"{"records":[],"cursor":0,"has_more":false}"#)
            }
            return (200, #"{"devices":[]}"#)
        }
        await runtime.cluster.cloud.refreshDevices()
        guard case .failed(_, true) = ops.phase(for: .cloudSync) else { return XCTFail() }
        let completed = expectation(description: "Retry succeeded")
        let subscription = ops.$phases.sink { phases in
            if case .succeeded = phases[.cloudSync] { completed.fulfill() }
        }
        ops.retry(.cloudSync)
        await fulfillment(of: [completed], timeout: 3)
        subscription.cancel()
        XCTAssertFalse(runtime.cluster.cloud.lastErrorWasSync)
        XCTAssertNotNil(runtime.cluster.cloud.lastSync)
        XCTAssertNil(runtime.cluster.cloud.errorMessage)
        XCTAssertTrue(ops.isRunning(.claudeTokenValidation))

        CloudAPIStub.handler = { _ in throw URLError(.notConnectedToInternet) }
        await runtime.cluster.cloud.logout()
        XCTAssertTrue(runtime.cluster.cloud.signedIn)
        XCTAssertFalse(runtime.cluster.cloud.lastErrorWasSync)
        guard case .failed(_, false) = ops.phase(for: .cloudSync) else { return XCTFail() }
        let unexpectedSync = expectation(description: "Logout failure must not start sync")
        unexpectedSync.isInverted = true
        let syncing = runtime.cluster.cloud.$syncing.filter { $0 }.sink { _ in unexpectedSync.fulfill() }
        ops.retry(.cloudSync)
        await fulfillment(of: [unexpectedSync], timeout: 0.1)
        syncing.cancel()
    }
}
