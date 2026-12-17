import AppKit
import Combine
import SwiftUI

final class AppRuntime {
    let model = PanelModel()
    let updater: UpdateChecker
    let operations = AsyncOperationStore()
    let status: StatusService
    let usage: UsageFetcher
    let cluster: ClusterManager
    let link: LinkMonitor
    let mesh: MeshMonitor
    let kiwi: KiwiVMMonitor
    let port: UInt16
    let sessionMonitor: AgentSessionMonitor
    var isSettingsWindowOpen: () -> Bool = { false }
    private(set) var activeSurfaces: Set<UISurfaceID> = []
    private(set) var uiPollTimer: Timer?
    private(set) var backgroundSessionTimer: Timer?
    private let hooks: Hooks
    private let vpsStore: KiwiVMCredentialStore
    private(set) var kiwiConfigurationPending = false
    private var loadingPreview = false
    private var loadingSnapshot = false
    private var syncedDeviceHost: String?
    private var accountChanges: AnyCancellable?
    private var kiwiConfigurationChanges: AnyCancellable?
    private var accountGeneration = 0
    private var deviceActionGeneration = 0
    private var autoPairGeneration = 0
    private var usageRefreshGeneration = 0
    private var sessionPollGeneration = 0
    private var actionInFlight = false
    private var loadingSessions = false

    struct Hooks {
        var readClaudeToken: () throws -> String? = { try ElinkClaudeTokenStore.shared.token() }
        var removeClaudeToken: () throws -> Void = { try ElinkClaudeTokenStore.shared.remove() }
        var deviceConnectionEnabled = { DeviceClient.isEnabled }
        var setDeviceConnectionEnabled: (Bool) -> Void = { DeviceClient.isEnabled = $0 }
        var autoPair = DeviceClient.autoPair
        var reloadDevice: (AppRuntime) -> Void = { runtime in
            runtime.reloadInfo()
            runtime.reloadPreview()
        }
        var localIPv4 = DeviceClient.localIPv4
        var copyToPasteboard: (String) -> Void = { value in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        }
        var setBridge = DeviceClient.setBridge
        var setMode = DeviceClient.setMode
        var reloadSnapshot: (AppRuntime) -> Void = { $0.reloadSnapshot() }
        var pollSessions: (AgentSessionMonitor, @escaping ([AgentSession]) -> Void) -> Void = {
            $0.poll(completion: $1)
        }
        var resetSessions: (AgentSessionMonitor) -> Void = { $0.reset() }
        var meshRefreshIfStale: (MeshMonitor) -> Void = { $0.refreshIfStale() }
        var kiwiStart: (KiwiVMMonitor) -> Void = { $0.start() }
        var kiwiRefreshIfStale: (KiwiVMMonitor) -> Void = { $0.refreshIfStale() }
        var kiwiStop: (KiwiVMMonitor) -> Void = { $0.stop() }
    }

    init(status: StatusService, usage: UsageFetcher, cluster: ClusterManager,
         link: LinkMonitor, mesh: MeshMonitor, kiwi: KiwiVMMonitor, port: UInt16,
         updater: UpdateChecker = UpdateChecker(), vpsStore: KiwiVMCredentialStore = .shared,
         sessionMonitor: AgentSessionMonitor = AgentSessionMonitor(), hooks: Hooks = Hooks()) {
        self.status = status
        self.usage = usage
        self.cluster = cluster
        self.link = link
        self.mesh = mesh
        self.kiwi = kiwi
        self.port = port
        self.updater = updater
        self.vpsStore = vpsStore
        self.sessionMonitor = sessionMonitor
        self.hooks = hooks
        model.vpsServers = vpsStore.servers()
        model.agentSessionsEnabled = AgentSessionMonitor.isEnabled
        model.deviceConnectionEnabled = hooks.deviceConnectionEnabled()
        if !model.deviceConnectionEnabled {
            model.deviceSummary = tr("屏幕连接已关闭", "Screen Connection off")
            model.deviceBadge = tr("已关闭", "Off")
        }
        bindActions()
        // 首次添加 VPS 时，reconfigure 异步写入凭据，内部的 start 可能仍读到空列表。
        kiwiConfigurationChanges = kiwi.$configured.removeDuplicates().dropFirst().sink { [weak self] configured in
            guard let self, configured, !self.activeSurfaces.isEmpty else { return }
            self.hooks.kiwiStart(self.kiwi)
        }
        accountChanges = cluster.cloud.$identity.dropFirst().sink { [weak self] _ in
            guard let self else { return }
            self.accountGeneration += 1
            self.model.claude = AgentStatus()
            self.model.codex = AgentStatus()
            self.model.gemini = AgentStatus()
            self.model.localAccounts = .init()
            self.model.claudeCost = nil
            self.model.codexCost = nil
            self.model.geminiCost = nil
            self.model.updatedText = tr("用量更新中…", "Updating usage…")
            if !self.activeSurfaces.isEmpty { self.hooks.reloadSnapshot(self) }
        }
    }

    deinit {
        uiPollTimer?.invalidate()
        backgroundSessionTimer?.invalidate()
    }

    func startBackgroundSessionPolling(interval: TimeInterval = 5) {
        guard backgroundSessionTimer == nil else { return }
        pollBackgroundSessions()
        backgroundSessionTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.pollBackgroundSessions()
        }
    }

    private func pollBackgroundSessions() {
        // 有界面时由 3 秒刷新统一扫描，避免叠加后台节拍。
        guard activeSurfaces.isEmpty else { return }
        reloadAgentSessions()
    }

    func registerSurface(_ id: UISurfaceID) {
        guard activeSurfaces.insert(id).inserted else { return }
        refreshPresentation()
        let first = activeSurfaces.count == 1
        if first {
            updater.checkAutomaticallyIfNeeded()
            startUIPolling()
        }
        reload()
        // 首次请求返回前 updatedAt 仍为空，其他界面不重复排队探测或计量请求。
        guard first else { return }
        hooks.meshRefreshIfStale(mesh)
        if kiwiConfigurationPending {
            reconfigureKiwi()
        } else {
            hooks.kiwiStart(kiwi)
            hooks.kiwiRefreshIfStale(kiwi)
        }
    }

    func unregisterSurface(_ id: UISurfaceID) {
        guard activeSurfaces.remove(id) != nil, activeSurfaces.isEmpty else { return }
        uiPollTimer?.invalidate()
        uiPollTimer = nil
        // 后台桥接仍依赖存活追踪，不能 reset 整个监视器。
        sessionMonitor.clearInspectionCache()
        hooks.kiwiStop(kiwi)
    }

    private func resetDeviceAction() {
        deviceActionGeneration += 1
        if actionInFlight { model.busy = false }
        actionInFlight = false
        model.deviceActionError = nil
        model.deviceReportedError = nil
        operations.reset(.deviceAction)
    }

    private func syncDeviceHost(previousHost: String? = nil) {
        let host = DeviceClient.host
        if let previous = previousHost ?? syncedDeviceHost, previous != host {
            resetDeviceAction()
            if model.deviceConnectionEnabled {
                model.deviceSummary = tr("正在连接设备…", "Connecting device…")
                model.deviceBadge = tr("连接中", "Connecting")
                model.deviceHealthy = false
            }
        }
        syncedDeviceHost = host
        model.deviceHost = host
    }

    private func refreshPresentation() {
        model.vpsServers = vpsStore.servers()
        model.deviceConnectionEnabled = hooks.deviceConnectionEnabled()
        if !model.deviceConnectionEnabled { model.deviceReportedError = nil }
        if activeSurfaces.count == 1 {
            let settingsOpen = isSettingsWindowOpen()
            if !settingsOpen || syncedDeviceHost == nil || model.deviceHost == syncedDeviceHost {
                syncDeviceHost()
            }
            if !settingsOpen {
                model.lighthouseURL = MeshMonitor.lighthouse
                model.settingsMessage = nil
            }
        }
        model.bridgeAddress = "http://\(hooks.localIPv4() ?? "127.0.0.1"):\(port)/v1/status"
        model.launchAtLogin = LaunchAtLogin.isEnabled()
        do {
            model.claudeCredentialState = try hooks.readClaudeToken() == nil
                ? .automatic : .configured
        } catch {
            model.claudeCredentialState = error as? ElinkClaudeTokenStoreError == .invalidToken
                ? .invalid : .unavailable
            if activeSurfaces.count == 1 {
                model.settingsMessage = tr("读取 Elink Claude token 失败：\(error.localizedDescription)",
                                           "Could not read Elink's Claude token: \(error.localizedDescription)")
            }
        }
    }

    private func setSettingsPhase(_ phase: AsyncOperationPhase, for scope: AsyncOperationScope) {
        operations.set(phase, for: scope)
        switch phase {
        case let .running(message, _, _), let .succeeded(message), let .failed(message, _):
            model.settingsMessage = message
        case .idle:
            model.settingsMessage = nil
        }
    }

    private func bindActions() {
        model.onSaveLighthouse = { [weak self] text in
            Log.user("save nebula lighthouse address")
            MeshMonitor.lighthouse = text
            self?.model.lighthouseURL = text
            self?.mesh.reconfigure(lighthouseURL: MeshMonitor.lighthouseURL(from: text))
        }
        model.onSetMode = { [weak self] mode in
            guard let self, self.model.deviceConnectionEnabled, !self.actionInFlight else { return }
            Log.user("change device display mode to \(mode)")
            let previousMode = self.model.mode
            self.model.mode = mode
            self.performAction(tr("正在切换页面…", "Switching page…"), revertMode: previousMode) {
                self.hooks.setMode(mode, $0)
            }
        }
        model.onDeviceRefresh = { [weak self] kind in
            Log.user("refresh device display kind=\(kind)")
            self?.performAction(kind == "smart"
                ? tr("正在请求智能刷新…", "Requesting smart refresh…")
                : tr("正在请求完整刷新…", "Requesting full refresh…")) {
                DeviceClient.refresh(kind, completion: $0)
            }
        }
        model.onRefreshAll = { [weak self] in
            guard let self, !self.model.refreshingUsage else { return }
            Log.user("refresh provider usage")
            self.model.updatedText = tr("正在刷新用量…", "Refreshing usage…")
            self.refreshUsage()
        }
        model.onSetDeviceConnectionEnabled = { [weak self] enabled in
            guard let self else { return }
            self.hooks.setDeviceConnectionEnabled(enabled)
            self.model.deviceConnectionEnabled = enabled
            self.model.settingsMessage = enabled
                ? tr("屏幕连接已开启", "Screen Connection on")
                : tr("屏幕连接已关闭", "Screen Connection off")
            Log.user("device connection \(enabled ? "enabled" : "disabled")")
            if enabled {
                self.model.deviceSummary = tr("正在连接设备…", "Connecting device…")
                self.model.deviceBadge = tr("连接中", "Connecting")
                self.reload()
            } else {
                self.autoPairGeneration += 1
                self.model.previewImage = nil
                self.resetDeviceAction()
                self.model.deviceSummary = tr("屏幕连接已关闭", "Screen Connection off")
                self.model.deviceBadge = tr("已关闭", "Off")
                self.model.deviceHealthy = false
                self.model.busy = false
                self.operations.reset(.deviceAutoPair)
            }
        }
        model.onSaveHost = { [weak self] host in
            let previousHost = DeviceClient.host
            DeviceClient.host = DeviceClient.normalizedHost(host)
            Log.user("save device address \(DeviceClient.host)")
            self?.syncDeviceHost(previousHost: previousHost)
            self?.model.settingsMessage = tr("地址已保存", "Address saved")
            self?.reload()
        }
        model.onAutoPair = { [weak self] in
            guard let self, self.model.deviceConnectionEnabled, !self.model.busy else { return }
            self.autoPairGeneration += 1
            let generation = self.autoPairGeneration
            let previousHost = DeviceClient.host
            Log.user("start device auto-pair")
            self.model.busy = true
            self.setSettingsPhase(.running(message: tr("正在查找屏幕…", "Searching for screen…")),
                                  for: .deviceAutoPair)
            self.hooks.autoPair({ [weak self] text in
                guard let self, self.autoPairGeneration == generation else { return }
                self.setSettingsPhase(.running(message: text), for: .deviceAutoPair)
            }) { [weak self] found in
                guard let self, self.autoPairGeneration == generation else { return }
                self.autoPairGeneration += 1
                self.model.busy = false
                guard self.model.deviceConnectionEnabled else { return }
                self.syncDeviceHost(previousHost: previousHost)
                Log.user(
                    found.map { "device auto-pair succeeded: \($0)" }
                        ?? "device auto-pair failed: no device found",
                    level: found == nil ? .warning : .info
                )
                let message = found.map { tr("配对成功：\($0)", "Paired: \($0)") }
                    ?? tr("未找到屏幕，请确认树莓派与本机在同一局域网",
                          "No screen found. Make sure the Raspberry Pi and this host are on the same LAN")
                self.setSettingsPhase(found == nil ? .failed(message: message) : .succeeded(message: message),
                                      for: .deviceAutoPair)
                self.reload()
            }
        }
        model.onCopyBridgeAddress = { [weak self] in
            guard let self else { return }
            guard let ip = self.hooks.localIPv4() else {
                self.model.bridgeAddress = "http://127.0.0.1:\(self.port)/v1/status"
                self.model.settingsMessage = tr("未找到局域网地址，请连接局域网后重试",
                                                "No LAN IPv4 address found; connect to your LAN and try again")
                return
            }
            let base = "http://\(ip):\(self.port)"
            self.model.bridgeAddress = "\(base)/v1/status"
            self.hooks.copyToPasteboard(base)
            self.model.settingsMessage = tr("已复制桥接地址：\(base)", "Copied bridge address: \(base)")
        }
        model.onPointHere = { [weak self] in
            guard let self, self.model.deviceConnectionEnabled, !self.actionInFlight else { return }
            self.deviceActionGeneration += 1
            let generation = self.deviceActionGeneration
            Log.user("set this host as device bridge")
            guard let ip = self.hooks.localIPv4() else {
                Log.warning("set bridge failed: local IPv4 unavailable", category: "user")
                let message = tr("无法取得本机局域网地址", "Cannot get this host's LAN address")
                self.setSettingsPhase(.failed(message: message), for: .deviceAction)
                return
            }
            let url = "http://\(ip):\(self.port)"
            self.operations.set(.running(message: tr("正在设置桥接…", "Setting bridge…")), for: .deviceAction)
            self.hooks.setBridge(url) { [weak self] error in
                guard let self, self.deviceActionGeneration == generation else { return }
                Log.user(
                    error.map { "set bridge failed: \($0.localizedDescription)" }
                        ?? "bridge set to \(url)",
                    level: error == nil ? .info : .warning
                )
                let message = error.map {
                    tr("设置失败：\($0.localizedDescription)", "Setup failed: \($0.localizedDescription)")
                } ?? tr("桥接已设置，设备将从 \(url)/v1/status 拉取数据",
                        "Bridge set. The device will pull data from \(url)/v1/status")
                self.setSettingsPhase(error == nil ? .succeeded(message: message) : .failed(message: message),
                                      for: .deviceAction)
            }
        }
        model.onSetAgentSessionsEnabled = { [weak self] enabled in
            guard let self else { return }
            AgentSessionMonitor.isEnabled = enabled
            self.model.settingsMessage = enabled
                ? tr("Agent 会话显示已开启", "Agent sessions display on")
                : tr("Agent 会话显示已关闭", "Agent sessions display off")
            Log.user("agent sessions \(enabled ? "enabled" : "disabled")")
            self.reloadAgentSessions()
        }
        model.onInspectSession = { [weak self] session, consumer, completion in
            self?.sessionMonitor.inspect(session: session, consumer: consumer, completion: completion)
        }
        model.onSaveClaudeToken = { [weak self] value, completion in
            guard let self else { completion(false); return }
            guard let token = ElinkClaudeTokenStore.normalizedToken(value) else {
                self.setSettingsPhase(.failed(message: tr("Claude token 格式无效", "Invalid Claude token")),
                                      for: .claudeTokenValidation)
                completion(false)
                return
            }
            self.model.claudeCredentialValidating = true
            let message = tr("正在向 Claude 验证 token…", "Validating token with Claude…")
            self.setSettingsPhase(.running(message: message), for: .claudeTokenValidation)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let validation = UsageFetcher.validateClaudeToken(token)
                DispatchQueue.main.async {
                    guard let self else { completion(false); return }
                    self.model.claudeCredentialValidating = false
                    switch validation {
                    case let .success(usage):
                        do {
                            try ElinkClaudeTokenStore.shared.save(token)
                            self.model.claudeCredentialState = .configured
                            let message = tr("Claude 长期 token 已验证并保存到 Elink Keychain",
                                             "Claude long-lived token validated and saved to the Elink Keychain")
                            self.setSettingsPhase(.succeeded(message: message), for: .claudeTokenValidation)
                            Log.user("save validated Elink Claude credential")
                            self.usage.acceptValidatedClaudeUsage(usage)
                            self.reload()
                            completion(true)
                        } catch {
                            let message = tr("保存 Claude token 失败：\(error.localizedDescription)",
                                             "Could not save Claude token: \(error.localizedDescription)")
                            self.setSettingsPhase(.failed(message: message), for: .claudeTokenValidation)
                            Log.warning("save Elink Claude credential failed: \(error.localizedDescription)",
                                        category: "user")
                            completion(false)
                        }
                    case let .failure(error):
                        self.setSettingsPhase(.failed(message: error.localizedDescription),
                                              for: .claudeTokenValidation)
                        Log.warning("validate Elink Claude credential failed: \(error.localizedDescription)",
                                    category: "user")
                        completion(false)
                    }
                }
            }
        }
        model.onRemoveClaudeToken = { [weak self] in
            guard let self else { return false }
            do {
                try self.hooks.removeClaudeToken()
                self.model.claudeCredentialState = .automatic
                self.operations.reset(.claudeTokenValidation)
                self.model.settingsMessage = tr("已移除 Elink token，恢复自动发现 Claude 凭据",
                                                "Elink token removed; using automatic Claude credential discovery")
                Log.user("remove Elink Claude credential")
                self.refreshUsage()
                return true
            } catch {
                self.model.settingsMessage = tr("移除 Claude token 失败：\(error.localizedDescription)",
                                                "Could not remove Claude token: \(error.localizedDescription)")
                Log.warning("remove Elink Claude credential failed: \(error.localizedDescription)",
                            category: "user")
                return false
            }
        }
        model.onOpenDeviceStatus = { [weak self] in
            guard let base = DeviceClient.baseURL else {
                Log.warning("open device status failed: device address is not configured", category: "user")
                self?.model.settingsMessage = tr("请先设置屏幕地址", "Set the screen address first")
                return
            }
            Log.user("open device status page \(base.appendingPathComponent("v1/device").absoluteString)")
            NSWorkspace.shared.open(base.appendingPathComponent("v1/device"))
        }
        model.onSaveVPS = { [weak self] veid, label, apiKey, completion in
            self?.saveVPSCredential(veid: veid, label: label, apiKey: apiKey,
                                    completion: completion)
        }
        model.onRemoveVPS = { [weak self] veid in self?.removeVPSCredential(veid: veid) }
        model.onRenameVPS = { [weak self] veid, label in
            self?.renameVPSCredential(veid: veid, label: label)
        }
    }

    /// 先向 KiwiVM 验证再落盘，避免保存不可用的凭据。
    private func saveVPSCredential(veid: String, label: String, apiKey: String,
                                   completion: @escaping (Bool) -> Void) {
        guard let veid = KiwiVMCredentialStore.normalizedVeid(veid) else {
            setSettingsPhase(.failed(message: KiwiVMCredentialError.invalidVeid.localizedDescription),
                             for: .vpsValidation)
            completion(false)
            return
        }
        guard let key = KiwiVMCredentialStore.normalizedApiKey(apiKey) else {
            setSettingsPhase(.failed(message: KiwiVMCredentialError.invalidApiKey.localizedDescription),
                             for: .vpsValidation)
            completion(false)
            return
        }
        let credential = VpsCredential(
            veid: veid,
            label: KiwiVMCredentialStore.normalizedLabel(label, veid: veid),
            apiKey: key
        )
        model.vpsSaving = true
        setSettingsPhase(.running(message: tr("正在向 KiwiVM 验证…", "Validating with KiwiVM…")),
                         for: .vpsValidation)
        kiwi.probe(credential: credential) { [weak self] result in
            guard let self else { completion(false); return }
            self.model.vpsSaving = false
            switch result {
            case .success:
                do {
                    try self.vpsStore.save(credential)
                    self.model.vpsServers = self.vpsStore.servers()
                    self.reconfigureKiwi()
                    let message = tr("\(credential.label) 已验证并保存", "\(credential.label) validated and saved")
                    self.setSettingsPhase(.succeeded(message: message), for: .vpsValidation)
                    Log.user("save kiwivm credential veid=\(veid)")
                    completion(true)
                } catch {
                    self.setSettingsPhase(.failed(message: error.localizedDescription), for: .vpsValidation)
                    Log.warning("save kiwivm credential veid=\(veid) failed: \(error.localizedDescription)",
                                category: "kiwivm")
                    completion(false)
                }
            case let .failure(error):
                self.setSettingsPhase(.failed(message: Self.vpsProbeMessage(error)), for: .vpsValidation)
                Log.warning("validate kiwivm credential veid=\(veid) failed: \(error)",
                            category: "kiwivm")
                completion(false)
            }
        }
    }

    private func reconfigureKiwi() {
        // reconfigure 会启动定时器并立即发请求。验证期间关掉界面时，留到下次打开再执行。
        kiwiConfigurationPending = activeSurfaces.isEmpty
        guard !kiwiConfigurationPending else { return }
        kiwi.reconfigure(credentials: vpsStore.load())
    }

    static func vpsProbeMessage(_ error: VpsFetchError) -> String {
        switch error {
        case .rejected:
            return tr("KiwiVM 拒绝了这组 VM ID 和 API key，请核对后重试",
                      "KiwiVM rejected this VM ID and API key; check them and try again")
        case .unreachable:
            return tr("连不上 KiwiVM，请稍后重试", "Cannot reach KiwiVM; try again shortly")
        case .malformed:
            return tr("KiwiVM 返回了看不懂的内容", "KiwiVM returned something unreadable")
        }
    }

    private func renameVPSCredential(veid: String, label: String) {
        do {
            let label = try vpsStore.rename(veid: veid, to: label)
            model.vpsServers = vpsStore.servers()
            kiwi.relabel(veid: veid, to: label)
            model.settingsMessage = tr("已改名为 \(label)", "Renamed to \(label)")
            Log.user("rename kiwivm credential veid=\(veid)")
        } catch {
            model.settingsMessage = error.localizedDescription
            Log.warning("rename kiwivm credential veid=\(veid) failed: \(error.localizedDescription)",
                        category: "kiwivm")
        }
    }

    private func removeVPSCredential(veid: String) {
        do {
            try vpsStore.remove(veid: veid)
            model.vpsServers = vpsStore.servers()
            reconfigureKiwi()
            model.settingsMessage = tr("已移除该服务器的 API key",
                                       "The server's API key has been removed")
            Log.user("remove kiwivm credential veid=\(veid)")
        } catch {
            model.settingsMessage = error.localizedDescription
            Log.warning("remove kiwivm credential veid=\(veid) failed: \(error.localizedDescription)",
                        category: "kiwivm")
        }
    }

    private func startUIPolling() {
        uiPollTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.reload()
        }
    }

    private func reload() {
        hooks.reloadSnapshot(self)
        reloadAgentSessions()
        model.natObservation = link.observation
        model.natUnavailable = link.unavailable
        guard model.deviceConnectionEnabled else { return }
        hooks.reloadDevice(self)
    }

    private func refreshUsage() {
        usageRefreshGeneration += 1
        let generation = usageRefreshGeneration
        model.refreshingUsage = true
        operations.set(.running(message: tr("正在刷新用量…", "Refreshing usage…")), for: .usageRefresh)
        usage.refresh(force: true) { [weak self] in
            guard let self, self.usageRefreshGeneration == generation else { return }
            self.model.refreshingUsage = false
            self.operations.set(self.usageRefreshResult(), for: .usageRefresh)
            self.reload()
        }
    }

    private func usageRefreshResult() -> AsyncOperationPhase {
        if usage.accountsInvalid {
            return .failed(message: tr("accounts.json 配置无效", "Invalid accounts.json"))
        }
        func results(for provider: String, automatic: @autoclosure () -> ProviderUsage)
            -> [(usage: ProviderUsage, explicit: Bool)] {
            if let accounts = usage.accounts(for: provider) {
                return accounts.map { ($0.usage, true) }
            }
            return [(automatic(), false)]
        }
        let entries = results(for: "claude", automatic: usage.claude)
            + results(for: "codex", automatic: usage.codex)
            + results(for: "gemini", automatic: usage.gemini)
        // 未配置的服务会返回空值，失败后保留的旧额度也不能算本次成功。
        let refreshed = entries.contains {
            $0.usage.error == nil && !$0.usage.isCached && $0.usage.fetchedAt != nil
        }
        if !refreshed {
            // 自动发现失败会标记为 *-unavailable，显式账号缺少文件时只有通用错误。
            let failed = entries.filter { $0.usage.error != nil }
            let failures = failed.map(\.usage)
            let explicit = failed.filter(\.explicit).map(\.usage)
            let request = failures.first {
                $0.quotaSource?.hasSuffix("-unavailable") != true
                    && $0.quotaSource != "claude-statusline"
                    && $0.error != tr("账号数据不可用", "Account data unavailable")
            }
            func observed(_ value: ProviderUsage) -> Bool {
                value.fetchedAt != nil || value.isCached || value.hasWindows
            }
            let preferred = request ?? explicit.first(where: observed) ?? explicit.first
                ?? failures.first(where: observed) ?? failures.first
            if let error = preferred?.error {
                return .failed(message: error)
            }
        }
        return .succeeded(message: tr("用量刷新完成", "Usage refresh complete"))
    }

    private func syncSessionPreference() -> Bool {
        let enabled = AgentSessionMonitor.isEnabled
        if !enabled && (model.agentSessionsEnabled || loadingSessions) {
            sessionPollGeneration += 1
            loadingSessions = false
            hooks.resetSessions(sessionMonitor)
        }
        if model.agentSessionsEnabled != enabled { model.agentSessionsEnabled = enabled }
        if !enabled {
            status.updateSessions([])
            if !model.agentSessions.isEmpty { model.agentSessions = [] }
        }
        return enabled
    }

    private func reloadAgentSessions() {
        guard syncSessionPreference(), !loadingSessions else { return }
        loadingSessions = true
        let generation = sessionPollGeneration
        hooks.pollSessions(sessionMonitor) { [weak self] sessions in
            guard let self, self.sessionPollGeneration == generation else { return }
            self.loadingSessions = false
            guard self.syncSessionPreference() else { return }
            self.status.updateSessions(sessions)
            withAnimation(.easeOut(duration: 0.2)) {
                self.model.agentSessions = sessions
            }
        }
    }

    private func reloadSnapshot() {
        guard !loadingSnapshot else { return }
        loadingSnapshot = true
        let generation = accountGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            // 快照先取：它顺带把当天的用量落库，成本汇总紧接着读的就是这一份
            let snapshot = self.status.snapshot()
            let localAccounts = self.usage.localAccounts
            let costs = Self.costSummaries()
            DispatchQueue.main.async {
                self.loadingSnapshot = false
                guard self.accountGeneration == generation else {
                    if !self.activeSurfaces.isEmpty { self.hooks.reloadSnapshot(self) }
                    return
                }
                withAnimation(.easeOut(duration: 0.3)) {
                    self.model.claude = snapshot.claude
                    self.model.codex = snapshot.codex
                    self.model.gemini = snapshot.gemini
                    self.model.localAccounts = localAccounts
                    self.model.claudeCost = costs.claude
                    self.model.codexCost = costs.codex
                    self.model.geminiCost = costs.gemini
                }
                self.model.updatedText = Self.updatedText(snapshot.usageFetchedAt)
            }
        }
    }

    /// 三家 provider 的成本汇总。定价表只读一次：它要落一次盘，各张卡片各自读一遍
    /// 是白读的。
    private static func costSummaries() -> (claude: CostSummary, codex: CostSummary, gemini: CostSummary) {
        let now = Date()
        let since = StatusService.dayKey(
            StatusService.aggregationCalendar.date(byAdding: .day, value: -29, to: now) ?? now)
        let table = Pricing.table()
        func summary(_ provider: String) -> CostSummary {
            UsageStats.costSummary(
                rows: UsageStore.shared.modelCategoryUsage(provider: provider, since: since),
                now: now, table: table)
        }
        return (summary("claude"), summary("codex"), summary("gemini"))
    }

    private func reloadPreview() {
        guard !loadingPreview else { return }
        loadingPreview = true
        DeviceClient.fetchPreview { [weak self] result in
            guard let self else { return }
            self.loadingPreview = false
            guard self.model.deviceConnectionEnabled else { return }
            if case let .success(data) = result, let image = NSImage(data: data) {
                self.model.previewImage = image
            }
        }
    }

    private func reloadInfo() {
        let host = DeviceClient.host
        DeviceClient.fetchInfo { [weak self] result in
            guard let self, self.model.deviceConnectionEnabled, DeviceClient.host == host,
                  !self.actionInFlight else { return }
            self.applyDeviceInfo(result)
        }
    }

    func applyDeviceInfo(_ result: Result<DeviceInfo, Error>) {
        switch result {
        case let .success(info):
            let reported = info.error?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasError = !(reported?.isEmpty ?? true)
            model.mode = info.mode
            model.showsMonitor = info.showsMonitor
            model.deviceSummary = Self.deviceSummary(info)
            model.deviceReportedError = hasError ? model.deviceSummary : nil
            model.deviceHealthy = !info.stale && !hasError
            if hasError {
                model.deviceBadge = tr("送屏异常", "Error")
            } else {
                model.deviceBadge = info.showsMonitor
                    ? tr("监控页", "Monitor")
                    : (info.stale ? tr("数据陈旧", "Stale") : tr("在线", "Online"))
            }
        case let .failure(error):
            model.deviceReportedError = nil
            model.deviceSummary = tr("设备离线 · \(error.localizedDescription)",
                                     "Device offline · \(error.localizedDescription)")
            model.deviceBadge = tr("离线", "Offline")
            model.deviceHealthy = false
            model.showsMonitor = false
        }
    }

    private func performAction(_ progress: String, revertMode: String? = nil,
                               action: (@escaping (Error?) -> Void) -> Void) {
        guard model.deviceConnectionEnabled, !actionInFlight else { return }
        deviceActionGeneration += 1
        let generation = deviceActionGeneration
        actionInFlight = true
        model.busy = true
        model.deviceActionError = nil
        model.deviceSummary = progress
        operations.set(.running(message: progress), for: .deviceAction)
        action { [weak self] error in
            guard let self, self.deviceActionGeneration == generation else { return }
            self.actionInFlight = false
            self.model.busy = false
            guard self.model.deviceConnectionEnabled else { return }
            if let error {
                Log.warning("device action failed: \(error.localizedDescription)", category: "user")
                if let revertMode { self.model.mode = revertMode }
                self.model.deviceSummary = tr("操作失败 · \(error.localizedDescription)",
                                              "Action failed · \(error.localizedDescription)")
                self.model.deviceActionError = self.model.deviceSummary
                self.operations.set(.failed(message: self.model.deviceSummary), for: .deviceAction)
            } else {
                self.model.deviceActionError = nil
                self.model.deviceSummary = tr("请求已发送，等待设备完成送屏…",
                                              "Request sent, waiting for the device to finish updating the screen…")
                self.operations.set(.succeeded(message: self.model.deviceSummary), for: .deviceAction)
                self.reload()
            }
        }
    }

    static func updatedText(_ fetchedAt: Date?) -> String {
        guard let fetchedAt else { return tr("用量更新中…", "Updating usage…") }
        let age = Int(Date().timeIntervalSince(fetchedAt))
        return age < 5
            ? tr("用量刚刚更新", "Usage just updated")
            : tr("用量 \(formatAge(age))前更新", "Usage updated \(formatAge(age)) ago")
    }

    static func segment(for mode: String) -> Int {
        ["dashboard", "claude", "codex", "gemini"].firstIndex(of: mode) ?? 0
    }

    static func deviceSummary(_ info: DeviceInfo) -> String {
        let connection = info.stale ? tr("数据陈旧", "Stale") : tr("设备在线", "Device online")
        let version = info.version.map { " v\($0)" } ?? ""
        // 屏幕停在监控页时报 mode 是错的：那是用量面板的排版，跟屏上正显示的东西无关
        let mode = info.showsMonitor
            ? tr("设备监控", "Device Monitor")
            : (["dashboard": tr("总览", "Overview"), "claude": "Claude", "codex": "Codex", "gemini": "Gemini"][info.mode] ?? info.mode)
        let refresh = ["full": tr("完整刷新", "Full refresh"),
                       "partial": tr("局部刷新", "Partial refresh"),
                       "none": tr("尚未刷新", "Not refreshed yet")][info.refreshKind]
            ?? info.refreshKind
        let age = info.lastRefreshAge.map { tr(" · \(formatAge($0))前送屏", " · pushed \(formatAge($0)) ago") } ?? ""
        if let error = info.error?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
            return "\(connection)\(version) · \(mode) · \(error)"
        }
        return "\(connection)\(version) · \(mode) · \(refresh)\(age)"
    }

    static func formatAge(_ seconds: Int) -> String {
        if seconds >= 3600 { return tr("\(seconds / 3600)小时", "\(seconds / 3600)h") }
        if seconds >= 60 { return tr("\(seconds / 60)分钟", "\(seconds / 60)min") }
        return tr("\(max(0, seconds))秒", "\(max(0, seconds))s")
    }
}
