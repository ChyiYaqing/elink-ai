import AppKit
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
    func testProviderStatusOnlyAppearsForLiveStates() {
        func height(_ status: AgentStatus) -> CGFloat {
            NSHostingView(rootView: LiveProviderStatus(status: status, theme: PanelTheme(.light))).fittingSize.height
        }
        XCTAssertEqual(height(AgentStatus()), 0)
        XCTAssertEqual(height(AgentStatus(state: "idle")), 0)
        XCTAssertGreaterThan(height(AgentStatus(state: "working")), 0)
        XCTAssertGreaterThan(height(AgentStatus(needsInput: true)), 0)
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
        let view = CompactPopoverView(
            model: model, operations: AsyncOperationStore(),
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
    func testMeshDetailFitsNarrowWidthAndRoutesToNetworkSettings() {
        let store = UsageStore(path: ":memory:")
        let model = PanelModel()
        let detail = MeshDetailView(mesh: MeshMonitor(store: store, lighthouseURL: nil),
                                    panel: model, theme: PanelTheme(.light), onBack: {})
        let host = NSHostingView(rootView: detail)
        host.frame = NSRect(x: 0, y: 0, width: 440, height: 900)
        host.layoutSubtreeIfNeeded()

        let placeholders = host.descendants
            .compactMap { ($0 as? NSTextField)?.placeholderString }
        XCTAssertFalse(placeholders.contains { $0.localizedCaseInsensitiveContains("lighthouse") })
        var requested: SettingsSection?
        model.onOpenSettings = { requested = $0 }
        XCTAssertEqual(detail.configureLighthouseButton.title, "配置 Lighthouse…")
        detail.configureLighthouseButton.action()
        XCTAssertEqual(requested, .network)
        for view in host.descendants
            where view is NSTextField || view is NSSegmentedControl {
            let frame = host.convert(view.bounds, from: view)
            XCTAssertGreaterThanOrEqual(frame.minX, host.bounds.minX)
            XCTAssertLessThanOrEqual(frame.maxX, host.bounds.maxX)
        }
    }

    @MainActor
    func testAnonymousQuotaHeadingSeparatesLocalLoginFromUnattributedQuota() {
        let local = (caption: "Login", email: "local@example.com")
        func heading(_ status: AgentStatus, loggedIn: Bool = true) -> String? {
            ProviderCard(name: "Claude", pet: PixelPet.claude, accent: .blue, status: status,
                         theme: PanelTheme(.light), localAccount: loggedIn ? local : nil) {}.anonymousQuotaHeading
        }
        let anonymous = AgentStatus(weekly: .init(percent: 20), accounts: nil)
        XCTAssertEqual(heading(anonymous), "额度归属未确认")
        XCTAssertNotEqual(heading(anonymous), local.email)
        XCTAssertNil(heading(anonymous, loggedIn: false))
        XCTAssertNil(heading(AgentStatus()))
        AppLanguage.current = .english
        XCTAssertEqual(heading(anonymous), "Quota owner unknown")
        XCTAssertEqual(heading(AgentStatus(error: "HTTP 500", accounts: [])), "Quota owner unknown")
    }

    @MainActor
    func testGeminiCLIEmailDoesNotHideAntigravityLocalLoginHeading() {
        let email = "both@example.test"
        let cliID = "auto-ebddba"
        let agyID = "auto-332f10"
        let cliAccount = QuotaAccount(
            id: cliID,
            label: QuotaIdentity.automaticLabel(cliID, product: "Gemini CLI"),
            usage: ProviderUsage(primary: UsageWindow(percent: 40)),
            email: email
        )
        let unidentifiedAgy = QuotaAccount(
            id: "node-local",
            label: "Antigravity",
            usage: ProviderUsage(weekly: UsageWindow(percent: 30)),
            unidentified: true
        )
        let identifiedAgy = QuotaAccount(
            id: agyID,
            label: QuotaIdentity.automaticLabel(agyID, product: "Antigravity"),
            usage: ProviderUsage(weekly: UsageWindow(percent: 30)),
            email: email
        )

        let cardWithCLIOnly = ProviderCard(
            name: "Gemini",
            pet: PixelPet.gemini,
            accent: .blue,
            status: AgentStatus(accounts: [unidentifiedAgy, cliAccount]),
            theme: PanelTheme(.light),
            localAccount: ("Local Antigravity login", email),
            localAccountProduct: "Antigravity"
        ) {}
        XCTAssertTrue(cardWithCLIOnly.showsLocalAccountHeading)

        let cardWithIdentifiedAgy = ProviderCard(
            name: "Gemini",
            pet: PixelPet.gemini,
            accent: .blue,
            status: AgentStatus(accounts: [identifiedAgy, cliAccount]),
            theme: PanelTheme(.light),
            localAccount: ("Local Antigravity login", email),
            localAccountProduct: "Antigravity"
        ) {}
        XCTAssertFalse(cardWithIdentifiedAgy.showsLocalAccountHeading)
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

    @MainActor
    func testProviderCardGeminiPrimaryLabelAndPlanBadgeFitNarrowCard() {
        let agyID = "auto-332f10"
        let cliID = "auto-ebddba"
        let agy = QuotaAccount(
            id: agyID,
            label: QuotaIdentity.automaticLabel(agyID, product: "Antigravity"),
            usage: ProviderUsage(primary: .init(percent: 25, resetMinutes: 180), weekly: .init(percent: 45, resetMinutes: 4_000)),
            email: "very.long.antigravity.user.name@example.org",
            plan: "Ultra"
        )
        let cli = QuotaAccount(
            id: cliID,
            label: QuotaIdentity.automaticLabel(cliID, product: "Gemini CLI"),
            usage: ProviderUsage(primary: .init(percent: 35, resetMinutes: 200)),
            email: "very.long.gemini.cli.user.name@example.org",
            plan: "Standard"
        )
        let card = ProviderCard(
            name: "Gemini",
            pet: PixelPet.gemini,
            accent: PanelTheme.geminiColor(dark: false),
            status: AgentStatus(state: "idle", accounts: [agy, cli]),
            theme: PanelTheme(.light),
            primaryIsFiveHour: false
        ) {}
        XCTAssertTrue(card.primaryIsFiveHour(for: agy))
        XCTAssertTrue(card.primaryIsFiveHour(for: nil))
        XCTAssertFalse(card.primaryIsFiveHour(for: cli))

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

    @MainActor
    func testProviderCardRespectsExplicitPrimaryIsFiveHourForNamedAndAnonymousGemini() {
        let namedCLI = QuotaAccount(
            id: "work-oauth",
            label: "Work",
            usage: ProviderUsage(primary: .init(percent: 25), primaryIsFiveHour: false)
        )
        let namedAgy = QuotaAccount(
            id: "agy-statusline",
            label: "Agy",
            usage: ProviderUsage(primary: .init(percent: 25), primaryIsFiveHour: true)
        )
        let namedCard = ProviderCard(
            name: "Gemini",
            pet: PixelPet.gemini,
            accent: PanelTheme.geminiColor(dark: false),
            status: AgentStatus(state: "idle", accounts: [namedCLI, namedAgy]),
            theme: PanelTheme(.light),
            primaryIsFiveHour: false
        ) {}
        XCTAssertFalse(namedCard.primaryIsFiveHour(for: namedCLI))
        XCTAssertTrue(namedCard.primaryIsFiveHour(for: namedAgy))

        let anonCLICard = ProviderCard(
            name: "Gemini",
            pet: PixelPet.gemini,
            accent: PanelTheme.geminiColor(dark: false),
            status: AgentStatus(state: "idle", primary: .init(percent: 30), primaryIsFiveHour: false),
            theme: PanelTheme(.light),
            primaryIsFiveHour: false
        ) {}
        XCTAssertFalse(anonCLICard.primaryIsFiveHour(for: nil))

        let anonAgyCard = ProviderCard(
            name: "Gemini",
            pet: PixelPet.gemini,
            accent: PanelTheme.geminiColor(dark: false),
            status: AgentStatus(state: "idle", primary: .init(percent: 30), primaryIsFiveHour: true),
            theme: PanelTheme(.light),
            primaryIsFiveHour: false
        ) {}
        XCTAssertTrue(anonAgyCard.primaryIsFiveHour(for: nil))

        let unidentifiedDevice = QuotaAccount(
            id: "node-linux1",
            label: "LinuxBox",
            usage: ProviderUsage(primary: .init(percent: 40)),
            unidentified: true
        )
        let agyRow = QuotaAccount(
            id: "auto-111111",
            label: QuotaIdentity.automaticLabel("auto-111111", product: "Antigravity"),
            usage: ProviderUsage(primary: .init(percent: 20))
        )
        let mixedCard = ProviderCard(
            name: "Gemini",
            pet: PixelPet.gemini,
            accent: PanelTheme.geminiColor(dark: false),
            status: AgentStatus(state: "idle", accounts: [agyRow, unidentifiedDevice]),
            theme: PanelTheme(.light),
            primaryIsFiveHour: false
        ) {}
        XCTAssertTrue(mixedCard.primaryIsFiveHour(for: agyRow))
        XCTAssertFalse(mixedCard.primaryIsFiveHour(for: unidentifiedDevice))

        let legacyNamed = QuotaAccount(
            id: "legacy-work",
            label: "Work",
            usage: ProviderUsage(primary: .init(percent: 35))
        )
        XCTAssertFalse(mixedCard.primaryIsFiveHour(for: legacyNamed))

        let longResetAnonCard = ProviderCard(
            name: "Gemini",
            pet: PixelPet.gemini,
            accent: PanelTheme.geminiColor(dark: false),
            status: AgentStatus(state: "idle", primary: .init(percent: 30, resetMinutes: 600)),
            theme: PanelTheme(.light),
            primaryIsFiveHour: false
        ) {}
        XCTAssertFalse(longResetAnonCard.primaryIsFiveHour(for: nil))

        let shortResetAnonCard = ProviderCard(
            name: "Gemini",
            pet: PixelPet.gemini,
            accent: PanelTheme.geminiColor(dark: false),
            status: AgentStatus(state: "idle", primary: .init(percent: 30, resetMinutes: 240)),
            theme: PanelTheme(.light),
            primaryIsFiveHour: false
        ) {}
        XCTAssertTrue(shortResetAnonCard.primaryIsFiveHour(for: nil))
    }

    @MainActor
    func testProviderCardCollidingLongIDsWithPlanBadgeFitThreeColumnWidth() {
        let eu = QuotaAccount(
            id: "company-international-eu-account",
            label: "Work",
            usage: ProviderUsage(primary: .init(percent: 20, resetMinutes: 120), weekly: .init(percent: 45, resetMinutes: 4_000)),
            plan: "Enterprise"
        )
        let us = QuotaAccount(
            id: "company-international-us-account",
            label: "Work",
            usage: ProviderUsage(primary: .init(percent: 35, resetMinutes: 90), weekly: .init(percent: 60, resetMinutes: 3_000)),
            plan: "Enterprise"
        )
        let card = ProviderCard(
            name: "Claude",
            pet: PixelPet.claude,
            accent: PanelTheme.claudeColor(dark: false),
            status: AgentStatus(state: "idle", accounts: [eu, us]),
            theme: PanelTheme(.light)
        ) {}
        let host = NSHostingView(rootView: card.frame(width: 228, alignment: .leading))
        host.frame = NSRect(x: 0, y: 0, width: 228, height: 1)
        host.frame.size.height = host.fittingSize.height
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(host.fittingSize.width, 228.5)
        for view in host.descendants {
            let frame = host.convert(view.bounds, from: view)
            XCTAssertLessThanOrEqual(frame.maxX, 228.5)
        }
    }

    func testCostSummaryUnpricedModelsAndProviderCardTooltip() {
        let now = StatusService.aggregationCalendar.date(
            from: DateComponents(year: 2026, month: 12, day: 20, hour: 12)
        )!
        let today = StatusService.dayKey(now)
        let rows = [
            ModelCategoryUsage(day: today, provider: "gemini", model: "gemini-4-hydrogen-tiered",
                               category: "input", tokens: 1_000_000),
            ModelCategoryUsage(day: today, provider: "codex", model: "zeta-preview",
                               category: "input", tokens: 100),
            ModelCategoryUsage(day: today, provider: "codex", model: "codex-auto-review",
                               category: "input", tokens: 200),
            ModelCategoryUsage(day: today, provider: "codex", model: "codex-auto-review",
                               category: "output", tokens: 300),
        ]
        let summary = UsageStats.costSummary(rows: rows, now: now, table: Pricing.builtIn)
        XCTAssertEqual(summary.todayCost, 1.5, accuracy: 0.000_001)
        XCTAssertTrue(summary.hasUnpriced)
        XCTAssertEqual(summary.unpricedModels, ["codex-auto-review", "zeta-preview"])

        XCTAssertEqual(
            ProviderCard.unpricedTooltip(for: summary),
            "以下模型没有定价，未计入金额：codex-auto-review、zeta-preview"
        )
        XCTAssertEqual(
            ProviderCard.unpricedTooltip(for: CostSummary(hasUnpriced: true)),
            "有模型没有定价，未计入金额"
        )

        UserDefaults.standard.set(AppLanguage.english.rawValue, forKey: AppLanguage.defaultsKey)
        XCTAssertEqual(
            ProviderCard.unpricedTooltip(for: summary),
            "Unpriced models excluded from cost: codex-auto-review, zeta-preview"
        )
        XCTAssertEqual(
            ProviderCard.unpricedTooltip(for: CostSummary(hasUnpriced: true)),
            "Some models have no pricing and are not counted"
        )
    }
}

extension NSView {
    var descendants: [NSView] {
        subviews + subviews.flatMap(\.descendants)
    }
}
