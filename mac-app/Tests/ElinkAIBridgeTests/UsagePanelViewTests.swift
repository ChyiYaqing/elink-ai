import AppKit
import CryptoKit
import SwiftUI
import XCTest
@testable import ElinkAIBridge

final class UsagePanelViewTests: XCTestCase {
    // 断言依赖中文文案；语言默认跟随系统，这里固定为中文保证在英文系统的 CI 上稳定
    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(AppLanguage.chinese.rawValue, forKey: AppLanguage.defaultsKey)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: AppLanguage.defaultsKey)
        super.tearDown()
    }

    @MainActor
    func testAgentSessionsCardDefaultsCollapsedAndExpandedRowsIncreaseHeight() {
        let session = AgentSession(
            id: "session-1",
            kind: .claude,
            title: "elink-ai",
            snippet: "修复弹窗布局",
            model: "claude-opus",
            lastModified: Date()
        )

        func height(initiallyExpanded: Bool = false) -> CGFloat {
            let host = NSHostingView(rootView: AgentSessionsCard(
                sessions: [session],
                theme: PanelTheme(.light),
                initiallyExpanded: initiallyExpanded
            ))
            host.frame = NSRect(x: 0, y: 0, width: 408, height: 1)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }

        XCTAssertGreaterThan(height(initiallyExpanded: true), height())
    }

    /// 展开输出必须真的撑出滚动区，否则箭头点了等于没反应。
    @MainActor
    func testAgentSessionOutputExpandsIntoScrollArea() {
        var session = AgentSession(
            id: "session-1",
            kind: .claude,
            title: "elink-ai",
            snippet: "修复弹窗布局",
            model: "claude-opus",
            lastModified: Date()
        )
        session.prompt = "修复弹窗布局"
        session.transcript = [
            TranscriptEntry(id: "0", role: .user, title: "", text: "修复弹窗布局"),
            TranscriptEntry(id: "1", role: .assistant, title: "", text: "先看看现有实现"),
            TranscriptEntry(id: "2", role: .tool, title: "Read", text: "UsagePanelView.swift"),
        ]

        func height(openOutputs: Set<String>) -> CGFloat {
            let host = NSHostingView(rootView: AgentSessionsCard(
                sessions: [session],
                theme: PanelTheme(.light),
                initiallyExpanded: true,
                initiallyOpenOutputs: openOutputs
            ))
            host.frame = NSRect(x: 0, y: 0, width: 408, height: 1)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }

        XCTAssertGreaterThan(height(openOutputs: ["session-1"]), height(openOutputs: []))
    }

    @MainActor
    func testDashboardHeightIsCappedAndMainContentScrolls() {
        let path = NSTemporaryDirectory() + "elink-panel-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = UsageStore(path: path)
        let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "local-node",
            nodeName: "Local Mac",
            clusterID: nil,
            clusterSecret: nil,
            timezone: nil
        ))
        let model = PanelModel()
        model.panelMaxHeight = 320
        let view = UsagePanelView(
            model: model,
            updater: UpdateChecker(currentVersion: "0.1.21-rc1"),
            cluster: cluster,
            mesh: MeshMonitor(store: store, lighthouseURL: nil),
            kiwi: KiwiVMMonitor(credentials: [])
        )
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()

        XCTAssertLessThanOrEqual(size.height, 320)
        XCTAssertTrue(host.descendants.contains { $0 is NSScrollView })
    }

    @MainActor
    func testEnglishStatsRangePickerFitsNarrowCard() throws {
        UserDefaults.standard.set(AppLanguage.english.rawValue, forKey: AppLanguage.defaultsKey)
        // 渲染会读库：注入临时库，测试不碰用户的真实数据库
        let path = NSTemporaryDirectory() + "elink-stats-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let view = UsageStatsView(
            provider: "codex",
            title: "Codex",
            pet: PixelPet.codex,
            accent: PanelTheme.codexColor(dark: false),
            theme: PanelTheme(.light),
            clusterNodes: [],
            store: UsageStore(path: path),
            onBack: {}
        )
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 384, height: 500)
        host.layoutSubtreeIfNeeded()

        let picker = try XCTUnwrap(
            host.descendants.compactMap { $0 as? NSSegmentedControl }.first
        )
        let pickerFrame = host.convert(picker.bounds, from: picker)
        XCTAssertGreaterThanOrEqual(pickerFrame.minX, host.bounds.minX)
        XCTAssertLessThanOrEqual(pickerFrame.maxX, host.bounds.maxX)
    }

    @MainActor
    func testScreenConnectionSettingsAreCollapsedByDefault() {
        XCTAssertFalse(deviceSettingsPlaceholders(
            enabled: true,
            expanded: false
        ).contains("例如 192.168.1.50:8766"))
        XCTAssertFalse(deviceSettingsPlaceholders(
            enabled: false,
            expanded: true
        ).contains("例如 192.168.1.50:8766"))
    }

    @MainActor
    func testExpandedScreenConnectionSettingsShowDeviceAddressControls() {
        XCTAssertTrue(deviceSettingsPlaceholders(
            enabled: true,
            expanded: true
        ).contains("例如 192.168.1.50:8766"))
    }

    @MainActor
    func testClaudeCredentialSettingsUseSecureInputAndFitPanel() throws {
        let cases: [(ClaudeCredentialState, String)] = [
            (.automatic, "粘贴长期 token"),
            (.configured, "粘贴新 token 以替换"),
            (.invalid, "粘贴新 token 以修复"),
        ]
        for (state, placeholder) in cases {
            let path = NSTemporaryDirectory() + "elink-panel-\(UUID().uuidString).db"
            defer { try? FileManager.default.removeItem(atPath: path) }
            let store = UsageStore(path: path)
            let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
                nodeID: "local-node",
                nodeName: "Local Mac",
                clusterID: nil,
                clusterSecret: nil,
                timezone: nil
            ))
            let model = PanelModel()
            model.showSettings = true
            model.claudeCredentialState = state
            let host = NSHostingView(rootView: UsagePanelView(
                model: model,
                updater: UpdateChecker(currentVersion: "0.1.21-rc3"),
                cluster: cluster,
                mesh: MeshMonitor(store: store, lighthouseURL: nil),
            kiwi: KiwiVMMonitor(credentials: [])
            ))
            host.frame = NSRect(x: 0, y: 0, width: 440, height: 900)
            host.layoutSubtreeIfNeeded()

            let field = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSecureTextField }.first)
            let frame = host.convert(field.bounds, from: field)
            XCTAssertGreaterThanOrEqual(frame.minX, host.bounds.minX)
            XCTAssertLessThanOrEqual(frame.maxX, host.bounds.maxX)
            XCTAssertEqual(
                field.placeholderString,
                placeholder
            )
            if state == .invalid {
                XCTAssertTrue(model.canRemoveClaudeCredential)
            }
        }
    }

    @MainActor
    private func deviceSettingsPlaceholders(enabled: Bool, expanded: Bool) -> [String] {
        let path = NSTemporaryDirectory() + "elink-panel-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = UsageStore(path: path)
        let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "local-node",
            nodeName: "Local Mac",
            clusterID: nil,
            clusterSecret: nil,
            timezone: nil
        ))
        let model = PanelModel()
        model.showSettings = true
        model.deviceConnectionEnabled = enabled
        let view = UsagePanelView(
            model: model,
            updater: UpdateChecker(currentVersion: "0.1.21-rc1"),
            cluster: cluster,
            mesh: MeshMonitor(store: store, lighthouseURL: nil),
            kiwi: KiwiVMMonitor(credentials: []),
            initialDeviceSettingsExpanded: expanded
        )
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 440, height: 900)
        host.layoutSubtreeIfNeeded()

        return host.descendants
            .compactMap { ($0 as? NSTextField)?.placeholderString }
    }

    /// Nebula 那一页现在开在面板里，和用量统计一样是一层覆盖。它原先是 720pt 宽的
    /// 独立窗口，搬进 440pt 的面板后，页面上的控件不能越出面板宽度。
    @MainActor
    func testMeshPageOpensInsideThePanelAndFitsItsWidth() {
        let path = NSTemporaryDirectory() + "elink-panel-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = UsageStore(path: path)
        let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "local-node",
            nodeName: "Local Mac",
            clusterID: nil,
            clusterSecret: nil,
            timezone: nil
        ))
        let model = PanelModel()
        model.showMesh = true
        let view = UsagePanelView(
            model: model,
            updater: UpdateChecker(currentVersion: "0.1.21-rc1"),
            cluster: cluster,
            mesh: MeshMonitor(store: store, lighthouseURL: nil),
            kiwi: KiwiVMMonitor(credentials: [])
        )
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 440, height: 900)
        host.layoutSubtreeIfNeeded()

        let placeholders = host.descendants
            .compactMap { ($0 as? NSTextField)?.placeholderString }
        XCTAssertTrue(
            placeholders.contains { $0.contains("lighthouse 地址") },
            "面板里应直接显示 Nebula 页面，实际输入框：\(placeholders)"
        )
        for view in host.descendants
            where view is NSTextField || view is NSSegmentedControl {
            let frame = host.convert(view.bounds, from: view)
            XCTAssertGreaterThanOrEqual(frame.minX, host.bounds.minX)
            XCTAssertLessThanOrEqual(frame.maxX, host.bounds.maxX)
        }
    }

    @MainActor
    func testLegacyClusterOffersCloudSignInInsteadOfPairing() {
        let path = NSTemporaryDirectory() + "elink-panel-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = UsageStore(path: path)
        let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "local-node",
            nodeName: "Local Mac",
            clusterID: "cluster-test",
            clusterSecret: Data(repeating: 1, count: 32).base64EncodedString(),
            timezone: "Asia/Singapore"
        ))
        let model = PanelModel()
        model.showSettings = true
        let view = UsagePanelView(
            model: model,
            updater: UpdateChecker(currentVersion: "0.1.21-rc1"),
            cluster: cluster,
            mesh: MeshMonitor(store: store, lighthouseURL: nil),
            kiwi: KiwiVMMonitor(credentials: []),
            initialClusterExpanded: true
        )
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 440, height: 900)
        host.layoutSubtreeIfNeeded()

        let placeholders = host.descendants
            .compactMap { ($0 as? NSTextField)?.placeholderString }
        XCTAssertFalse(placeholders.contains("Elink 密码"))
        XCTAssertFalse(placeholders.contains { $0.contains("配对码") || $0.contains("集群主机地址") })
        let auth = NSHostingView(rootView: CloudAuthView(cloud: cluster.cloud, close: {}))
        auth.frame = NSRect(origin: .zero, size: CloudAuthView.size)
        auth.layoutSubtreeIfNeeded()
        XCTAssertTrue(auth.descendants.contains { ($0 as? NSSecureTextField)?.placeholderString == "Elink 密码" })
        XCTAssertTrue(auth.descendants.contains { ($0 as? NSTextField)?.placeholderString == "name@example.com" })
    }

    @MainActor
    func testCloudSettingsPreview() async throws {
        let path = NSTemporaryDirectory() + "elink-cloud-preview-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = UsageStore(path: path)
        let session = CloudSession(email: "elink.test@gmail.com", token: "preview",
                                   secret: .generate(timezone: "Asia/Singapore"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        CloudAPIStub.handler = { request in
            if request.url?.path == "/v1/sync" {
                XCTAssertEqual(request.httpMethod, "POST")
                return (200, #"{"cursor":0,"records":[],"has_more":false}"#)
            }
            XCTAssertEqual(request.url?.path, "/v1/devices")
            XCTAssertEqual(request.httpMethod, "GET")
            return (200, """
            {"current":"mac","devices":[
                {"id":"mac","name":"MacBook Air","last_seen_at":1797249600},
                {"id":"mini","name":"Mac mini","last_seen_at":1797249400}
            ]}
            """)
        }
        defer { CloudAPIStub.handler = nil }
        let modes: [(String, CloudIdentity?)] = [
            ("entry", nil), ("login", nil), ("register", nil), ("expired", .expired(CloudIdentity.active(session).owner)),
            ("devices", .active(session))
        ]
        for (mode, identity) in modes {
            if mode == "devices" {
                store.upsertClusterNode(ClusterNodeRecord(nodeID: "mini", name: "Mac mini",
                                                          lastSeenAt: Date(), lastSyncAt: Date()))
            }
            let credentials = ClusterCredentials(nodeID: "mac", nodeName: "MacBook Air", cloud: identity)
            let cluster = ClusterManager(store: store, credentials: credentials,
                                         cloudAPI: CloudAPI(session: URLSession(configuration: config)))
            if mode == "devices" {
                let synced = await cluster.cloud.syncNow()
                XCTAssertTrue(synced)
                let refreshed = await cluster.cloud.refreshDevices()
                XCTAssertTrue(refreshed)
                XCTAssertEqual(cluster.cloud.devices.map(\.id), ["mac", "mini"])
            }
            let model = PanelModel()
            model.showSettings = true
            model.theme = .washi
            let view = UsagePanelView(
                model: model, updater: UpdateChecker(currentVersion: "0.1.31"), cluster: cluster,
                mesh: MeshMonitor(store: store, lighthouseURL: nil), kiwi: KiwiVMMonitor(credentials: []),
                initialClusterExpanded: true
            )
            let host: NSView
            let inPanel = mode == "devices" || mode == "entry"
            if inPanel {
                host = NSHostingView(rootView: view)
                host.frame = NSRect(x: 0, y: 0, width: 440, height: 700)
            } else {
                XCTAssertNotNil(CloudAuthView.artwork)
                let auth = CloudAuthView(cloud: cluster.cloud, registering: mode == "register", close: {})
                host = NSHostingView(rootView: auth.environment(\.colorScheme, mode == "expired" ? .dark : .light))
                host.frame = NSRect(origin: .zero, size: CloudAuthView.size)
            }
            host.layoutSubtreeIfNeeded()

            let fields = host.descendants.compactMap { $0 as? NSTextField }
            let secure = fields.compactMap { ($0 as? NSSecureTextField)?.placeholderString }
            if !inPanel { XCTAssertEqual(secure.count, mode == "register" ? 3 : 1) }
            XCTAssertEqual(secure.contains("Elink 密码"), mode == "login" || mode == "expired")
            XCTAssertEqual(secure.contains("新密码，至少 12 个字符"), mode == "register")
            XCTAssertEqual(secure.contains("确认新密码"), mode == "register")
            XCTAssertEqual(secure.contains("6 位邮件验证码"), mode == "register")
            for field in fields {
                let frame = host.convert(field.bounds, from: field)
                XCTAssertGreaterThanOrEqual(frame.minX, host.bounds.minX)
                XCTAssertLessThanOrEqual(frame.maxX, host.bounds.maxX)
                if !inPanel {
                    XCTAssertGreaterThanOrEqual(frame.minY, host.bounds.minY)
                    XCTAssertLessThanOrEqual(frame.maxY, host.bounds.maxY)
                    XCTAssertLessThanOrEqual(frame.maxX, host.bounds.midX)
                }
            }

            if let directory = ProcessInfo.processInfo.environment["ELINK_CLOUD_PREVIEW_DIR"] {
                let url = URL(fileURLWithPath: directory, isDirectory: true)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                try png.write(to: url.appendingPathComponent("cloud-\(mode).png"))
            }
        }
    }

    func testClusterNodeDetailsResolveAddressForRemoteAndLocalNodes() {
        let remote = UsagePanelView.clusterNodeDetails(
            ClusterNodeRecord(nodeID: "node-b", name: "Studio",
                              endpoint: "http://10.1.7.106:8765",
                              lastSeenAt: Date(timeIntervalSince1970: 1_700_000_000),
                              lastSyncAt: nil),
            isLocal: false, localEndpoint: "http://192.168.1.2:8765", peers: []
        ).map(\.value)
        XCTAssertEqual(remote.first, "http://10.1.7.106:8765")
        XCTAssertTrue(remote.contains("node-b"), "详情应包含节点 ID，实际：\(remote)")
        XCTAssertTrue(remote.contains("尚未同步"), "从未同步的节点应说明未同步，实际：\(remote)")

        // 尚未记录 endpoint 时回落到 Bonjour 发现结果
        let discovered = UsagePanelView.clusterNodeDetails(
            ClusterNodeRecord(nodeID: "node-b", name: "Studio", endpoint: nil,
                              lastSeenAt: nil, lastSyncAt: nil),
            isLocal: false, localEndpoint: nil,
            peers: [DiscoveredClusterPeer(nodeID: "node-b", name: "Studio",
                                          endpoint: "http://10.1.7.9:8765",
                                          clusterID: "cluster-test", pairable: false)]
        ).map(\.value)
        XCTAssertEqual(discovered.first, "http://10.1.7.9:8765")

        // 本机节点记录不含 endpoint，改用局域网地址
        let local = UsagePanelView.clusterNodeDetails(
            ClusterNodeRecord(nodeID: "local-node", name: "Air", endpoint: nil,
                              lastSeenAt: Date(), lastSyncAt: nil),
            isLocal: true, localEndpoint: "http://192.168.1.2:8765", peers: []
        ).map(\.value)
        XCTAssertEqual(local, ["http://192.168.1.2:8765", "local-node"])
    }

    @MainActor
    func testTappedClusterNodeRevealsConnectionDetail() {
        let path = NSTemporaryDirectory() + "elink-panel-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = UsageStore(path: path)
        store.upsertClusterNode(ClusterNodeRecord(
            nodeID: "node-b", name: "Studio",
            endpoint: "http://10.1.7.106:8765",
            lastSeenAt: Date(), lastSyncAt: Date()
        ))
        let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "local-node",
            nodeName: "Local Host",
            clusterID: "cluster-test",
            clusterSecret: Data(repeating: 1, count: 32).base64EncodedString(),
            timezone: "Asia/Singapore"
        ))

        func clusterCardHeight(expandedNodeID: String?) -> CGFloat {
            let model = PanelModel()
            model.showSettings = true
            model.panelMaxHeight = 3000
            let view = UsagePanelView(
                model: model,
                updater: UpdateChecker(currentVersion: "0.1.21-rc1"),
                cluster: cluster,
                mesh: MeshMonitor(store: store, lighthouseURL: nil),
            kiwi: KiwiVMMonitor(credentials: []),
                initialClusterExpanded: true,
                initialExpandedNodeID: expandedNodeID
            )
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 440, height: 1)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }

        XCTAssertGreaterThan(clusterCardHeight(expandedNodeID: "node-b"),
                             clusterCardHeight(expandedNodeID: nil),
                             "点击节点后应展开连接信息，面板应变高")
        XCTAssertEqual(clusterCardHeight(expandedNodeID: "missing-node"),
                       clusterCardHeight(expandedNodeID: nil),
                       "只有被点击的节点会展开")
    }

    func testQuotaOwnerUsesAliasesAndDisambiguatesDuplicatesWithoutGuessing() {
        let work = QuotaAccount(id: "work", label: "Pro", usage: ProviderUsage())
        let personal = QuotaAccount(id: "personal", label: "Pro", usage: ProviderUsage())
        let regular = UsagePresentation.QuotaOwner(work, among: [work])
        XCTAssertEqual(regular.visibleName, "Pro")
        XCTAssertEqual(regular.fullName, "Pro · work")
        XCTAssertEqual(UsagePresentation.QuotaOwner(work, among: [work, personal]).visibleName, "work")
        XCTAssertEqual(UsagePresentation.QuotaOwner(personal, among: [work, personal]).visibleName, "personal")
        XCTAssertEqual(UsagePresentation.QuotaOwner(nil).visibleName, "账号未标识")
        let fallback = QuotaIdentity.node("node-b", name: "Mac mini", usage: ProviderUsage())
        let unidentified = UsagePresentation.QuotaOwner(fallback)
        XCTAssertEqual(unidentified.heading, "Mac mini")
        XCTAssertEqual(unidentified.identityCaption, "账号未识别")
        XCTAssertFalse(unidentified.tagsWindows, "设备名已在分组标题中，不能挤掉额度窗口标题")
        XCTAssertTrue(regular.tagsWindows, "保留显式账号别名")
        XCTAssertNil(regular.identityCaption)
    }

    func testEmailReplacesTheLabelInTheHeadingWithoutRepeatingOnEachWindow() {
        let account = QuotaAccount(id: "auto-work", label: "Account E4BD4F",
                                   usage: ProviderUsage(), email: "me@example.test")
        let owner = UsagePresentation.QuotaOwner(account)
        XCTAssertEqual(owner.heading, "me@example.test")
        XCTAssertEqual(owner.fullName, "me@example.test · auto-work")
        XCTAssertFalse(owner.tagsWindows)
        XCTAssertTrue(UsagePresentation.QuotaOwner(nil).tagsWindows)
    }

    func testQuotaOwnerDoesNotAppendSourceNodeToRecognizedAccount() {
        let nodeName = "A very long MacBook Air device name"
        let identified = QuotaAccount(id: "auto-work", label: "Account E4BD4F",
                                      usage: ProviderUsage(), sourceNode: nodeName)
        let owner = UsagePresentation.QuotaOwner(identified)
        XCTAssertEqual(owner.heading, "Account E4BD4F")
        XCTAssertEqual(owner.visibleName, "Account E4BD4F")
        XCTAssertEqual(owner.fullName, "Account E4BD4F · auto-work")
        XCTAssertNil(owner.identityCaption)
        XCTAssertEqual(identified.sourceNode, nodeName, "Keep provenance on the quota data")
    }

    func testReportedQuotaDoesNotCallAnUnknownResetAnInactiveWindow() {
        XCTAssertEqual(UsagePresentation.quotaResetText(nil), "重置时间未知")
        XCTAssertEqual(UsagePresentation.quotaResetText(25), "25m 后重置")
        let weeklyOnly = AgentStatus(weekly: UsageWindow(percent: 10))
        XCTAssertEqual(UsagePresentation.missingPrimaryText(weeklyOnly), "当前无活跃的 5 小时窗口")
    }

    @MainActor
    func testNamedQuotaWindowsFitAThreeProviderCard() {
        let work = QuotaAccount(id: "work", label: "一个比较长的工作账号别名",
            usage: ProviderUsage(primary: UsageWindow(percent: 100, resetMinutes: 25),
                                 weekly: UsageWindow(percent: 95, resetMinutes: 3_000),
                                 scopedLimits: [ScopedLimit(id: "opus", title: "Opus 订阅模型",
                                    window: UsageWindow(percent: 100, resetMinutes: 200))],
                                 extraUsage: ExtraUsage(used: 10, limit: 20, percent: 50, unit: "USD"),
                                 creditBalance: 244))
        let card = ProviderCard(name: "Claude", pet: PixelPet.claude,
                                accent: PanelTheme.claudeColor(dark: false),
                                status: AgentStatus(state: "idle", accounts: [work]),
                                theme: PanelTheme(.light)) {}
        let host = NSHostingView(rootView: card.frame(width: 196, alignment: .leading))
        host.frame = NSRect(x: 0, y: 0, width: 196, height: 1)
        host.frame.size.height = host.fittingSize.height
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(host.fittingSize.width, 196.5)
        for view in host.descendants {
            let frame = host.convert(view.bounds, from: view)
            XCTAssertLessThanOrEqual(frame.maxX, 196.5)
        }
    }

    /// Claude 和 Codex 并排，两张卡的 7 天进度条必须在同一水平线上。
    ///
    /// 它们之所以会错开，是因为上面那段 5 小时窗口有两个分支：有用量时画
    /// 「大数字 + 进度条 + 重置时间」，没有活跃窗口时只画「大数字 + 一行说明」，
    /// 少了一条进度条的高度。实测错开 10pt，两张卡摆在一起一眼就看得出来。
    @MainActor
    func testFiveHourBlockKeepsItsHeightWithoutAnActiveWindow() {
        func cardHeight(primary: UsageWindow) -> CGFloat {
            var status = AgentStatus()
            status.state = "idle"
            status.primary = primary
            status.weekly = UsageWindow(percent: 36, resetMinutes: 4941)
            let card = ProviderCard(name: "Codex", pet: PixelPet.codex,
                                    accent: PanelTheme.codexColor(dark: false),
                                    status: status, theme: PanelTheme(.light)) {}
            let host = NSHostingView(rootView: card)
            host.frame = NSRect(x: 0, y: 0, width: 215, height: 1)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }

        XCTAssertEqual(cardHeight(primary: UsageWindow(percent: 47, resetMinutes: 40)),
                       cardHeight(primary: UsageWindow()),
                       accuracy: 0.5,
                       "有没有活跃的 5 小时窗口，这一段都要一样高")
    }

    /// 额外用量和成本是两张卡并排时新增的整块内容：宽度只有 215pt，写不下就会
    /// 挤出卡片。这里守住「渲染得出来、且不溢出」这条底线。
    @MainActor
    func testExtraUsageAndCostSectionsRenderInsideTheNarrowCard() {
        var status = AgentStatus()
        status.state = "idle"
        status.primary = UsageWindow(percent: 9, resetMinutes: 40)
        status.weekly = UsageWindow(percent: 39, resetMinutes: 2_600)
        status.scopedLimits = [ScopedLimit(
            id: "claude-opus-5", title: "Opus",
            window: UsageWindow(percent: 61, resetMinutes: 2_600)
        )]

        func cardHeight(extra: ExtraUsage?, cost: CostSummary?) -> CGFloat {
            var value = status
            value.extraUsage = extra
            let card = ProviderCard(name: "Claude", pet: PixelPet.claude,
                                    accent: PanelTheme.claudeColor(dark: false),
                                    status: value, theme: PanelTheme(.light), cost: cost) {}
            let host = NSHostingView(rootView: card)
            host.frame = NSRect(x: 0, y: 0, width: 215, height: 1)
            host.frame.size.height = host.fittingSize.height
            host.layoutSubtreeIfNeeded()
            for view in host.descendants {
                let frame = host.convert(view.bounds, from: view)
                XCTAssertLessThanOrEqual(frame.maxX, host.bounds.maxX + 0.5, "内容溢出卡片右边界")
            }
            return host.fittingSize.height
        }

        // Codex 那半边：额度按积分计，还多一行积分余额，字串比金额那版更长
        status.creditBalance = 1_250.5
        let credits = cardHeight(
            extra: ExtraUsage(used: 250, limit: 1_000, percent: 25,
                              unit: ExtraUsage.creditsUnit), cost: nil)
        XCTAssertGreaterThan(credits, 0)
        status.creditBalance = nil

        let bare = cardHeight(extra: nil, cost: nil)
        let withExtra = cardHeight(
            extra: ExtraUsage(used: 10.3, limit: 100, percent: 10.3, unit: "USD"), cost: nil)
        let withBoth = cardHeight(
            extra: ExtraUsage(used: 10.3, limit: 100, percent: 10.3, unit: "USD"),
            cost: CostSummary(todayCost: 0.04, todayTokens: 15_000,
                              monthCost: 254.24, monthTokens: 218_000_000))
        XCTAssertGreaterThan(withExtra, bare, "额外用量应当占一块地方")
        XCTAssertGreaterThan(withBoth, withExtra, "成本应当再占一块")
    }

    /// 这套颜色存在的理由就是「同一屏上分得开」。先试过按 nodeID 哈希取色，实测
    /// 四台机器里三台撞成同一个颜色——6 个色位下四台不撞的概率只有 28%。
    func testEveryClusterMemberGetsADistinctColor() {
        let nodes = [
            "8469bfa8-c559-4a3b-8760-f7a594ca2ae8", // MacBook Air
            "68aac07c-8e0d-4450-9e56-1434d18affed", // Mac mini
            "b3b60b6b-56c2-4183-85f5-d568f070373e", // iMac
            "fb4beca5-6318-48c1-8382-ba2fa371a9a4", // 3BP
        ]
        let colors = UsageStats.deviceColors(for: nodes)
        XCTAssertEqual(colors.count, nodes.count)
        XCTAssertEqual(Set(colors.values).count, nodes.count, "四台设备必须四个颜色")

        // 传入顺序不影响分配：每台主机排出来的结果要一致，跨屏对照才成立
        XCTAssertEqual(UsageStats.deviceColors(for: nodes.reversed()), colors)
        XCTAssertEqual(UsageStats.deviceColors(for: nodes + nodes), colors, "重复项不占色位")
        for color in colors.values {
            XCTAssertTrue(UsageStats.devicePalette.contains(color))
        }

        // 花名册之外的来源仍要有个稳定颜色，而不是每次重绘都在变
        XCTAssertEqual(UsageStats.fallbackDeviceColor("stranger"),
                       UsageStats.fallbackDeviceColor("stranger"))
        XCTAssertEqual(UsageStats.fallbackDeviceColor(nil), UsageStats.devicePalette[0])
    }

    /// Codex 常常只有一台机器在用。以前要求「至少两台有数据」，于是这一块整个消失，
    /// 而「数据源」筛选器还在——页面一边说这是多机环境一边不给分布。一张 100% 的
    /// 卡片是明确回答：其余机器没用过。
    func testDeviceShareAppearsEvenWhenOnlyOneHostHasUsage() {
        XCTAssertTrue(UsageStats.showsDeviceShare(
            clusterNodes: 2, filteredToOneHost: false, devicesWithUsage: 1
        ), "只有一台有用量也要显示，这正是 Codex 的常态")
        XCTAssertTrue(UsageStats.showsDeviceShare(
            clusterNodes: 2, filteredToOneHost: false, devicesWithUsage: 2
        ))
        // 没组集群时没有「别的机器」可言
        XCTAssertFalse(UsageStats.showsDeviceShare(
            clusterNodes: 1, filteredToOneHost: false, devicesWithUsage: 1
        ))
        // 已经筛到单台，占比只会是 100%，是同义反复
        XCTAssertFalse(UsageStats.showsDeviceShare(
            clusterNodes: 2, filteredToOneHost: true, devicesWithUsage: 1
        ))
        // 该时段谁都没用过，空区块没有意义
        XCTAssertFalse(UsageStats.showsDeviceShare(
            clusterNodes: 2, filteredToOneHost: false, devicesWithUsage: 0
        ))
    }
}

private extension NSView {
    var descendants: [NSView] {
        subviews + subviews.flatMap(\.descendants)
    }
}
