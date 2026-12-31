import AppKit
import SwiftUI
import XCTest
@testable import ElinkAIBridge

final class SSHServerViewTests: XCTestCase {
    private var savedLanguage: Any?
    private let server = SSHServer(name: "web-1", host: "203.0.113.7", user: "demo")

    override func setUp() {
        super.setUp()
        savedLanguage = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        AppLanguage.current = .chinese
    }

    override func tearDown() {
        UserDefaults.standard.set(savedLanguage, forKey: AppLanguage.defaultsKey)
        super.tearDown()
    }

    private func reading() -> SSHReading {
        SSHReading(system: .linux, hostname: "web-1", os: "Ubuntu 26.04.1 LTS", cores: 4, uptimeSeconds: 1_054_800,
                   load: [0.42, 1.38, 3.9], cpuPercent: 12.4, cpuIOWaitPercent: 35.2,
                   memory: VpsUsagePair(used: 1_300_000_000, total: 4_100_000_000),
                   swap: VpsUsagePair(used: 99 << 20, total: 1 << 30),
                   disk: VpsUsagePair(used: 21 << 30, total: 80 << 30),
                   network: SSHThroughput(incomingTotal: 128 << 30, outgoingTotal: 48 << 30,
                                          incomingPerSecond: 1_258_291, outgoingPerSecond: 12_600),
                   diskIO: SSHThroughput(incomingTotal: 5 << 30, outgoingTotal: 9 << 30), fetchedAt: Date())
    }

    private let allFailures: [SSHFailure] = [.invalid("端口不对"), .authentication, .keyUnreadable, .passphrase,
                                             .hostKeyChanged, .hostKeyUnverified, .unreachable, .timedOut,
                                             .unsupportedSystem, .malformed]

    // MARK: - 数字

    func testBytesPickAReadableUnit() {
        XCTAssertEqual(SSHFormat.bytes(0), "0 B")
        XCTAssertEqual(SSHFormat.bytes(999), "999 B")
        XCTAssertEqual(SSHFormat.bytes(1000), "1.0 KB", "不出现四位数")
        XCTAssertEqual(SSHFormat.bytes(12_600), "12.3 KB")
        XCTAssertEqual(SSHFormat.bytes(Double(128 << 30)), "128 GB")
        XCTAssertEqual(SSHFormat.sinceBoot(48 << 30), "开机以来 48.0 GB")
    }

    func testMissingValuesAreNeverShownAsZero() {
        XCTAssertEqual(SSHFormat.percent(nil), "—")
        XCTAssertEqual(SSHFormat.load(nil), "—")
        XCTAssertEqual(SSHFormat.uptime(nil), "—")
        XCTAssertEqual(SSHFormat.sinceBoot(nil), "开机以来 —")
        XCTAssertNil(SSHFormat.loadFraction(nil, cores: 4))
        XCTAssertNil(SSHFormat.loadFraction(1, cores: 0))
        XCTAssertEqual(SSHFormat.percent(0), "0%")
    }

    func testCPUDetailExplainsTheWaitingPart() {
        var value = reading()
        XCTAssertEqual(SSHFormat.cpuDetail(value), "计算 12% · 等磁盘 35%")
        value.cpuIOWaitPercent = nil
        XCTAssertNil(SSHFormat.cpuDetail(value))
    }

    func testLoadRingIsScaledByCoresAndStopsAtAFullCircle() {
        XCTAssertEqual(SSHFormat.loadFraction(1, cores: 4), 0.25)
        XCTAssertEqual(SSHFormat.loadFraction(9, cores: 4), 1)
        XCTAssertEqual(SSHFormat.fraction(-3), 0)
    }

    func testLoadKeepsAtMostFourCharacters() {
        XCTAssertEqual([0.424, 9.999, 12.34, 99.96, 123.4].map(SSHFormat.load), ["0.42", "10.0", "12.3", "100", "123"])
    }

    func testUptimeAndAgeUseTheTwoLargestUnits() {
        XCTAssertEqual(SSHFormat.uptime(59), "0 分钟")
        XCTAssertEqual(SSHFormat.uptime(3_900), "1 小时 5 分钟")
        XCTAssertEqual(SSHFormat.uptime(1_054_800), "12 天 5 小时")
        XCTAssertEqual([5, 300, 7_200, 200_000, -4].map(SSHFormat.ago), ["5 秒前", "5 分钟前", "2 小时前", "2 天前", "0 秒前"])
    }

    // MARK: - 文案

    func testEveryFailureHasItsOwnSentenceInBothLanguages() {
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            let sentences = allFailures.map { SSHServerCard.notice(for: $0, server: server) }
            XCTAssertEqual(Set(sentences).count, allFailures.count)
            XCTAssertFalse(sentences.contains(""))
        }
    }

    func testAuthenticationSentenceDependsOnTheLoginMethod() {
        let sentences = SSHServer.Auth.allCases.map { auth -> String in
            var server = server
            server.auth = auth
            return SSHServerCard.notice(for: .authentication, server: server)
        }
        XCTAssertEqual(Set(sentences).count, 3)
        XCTAssertTrue(sentences[1].contains("密码不对"))
    }

    func testChangedHostKeyAsksToVerifyBeforeForgettingTheKey() throws {
        var server = server
        XCTAssertEqual(SSHServerCard.forgetHostCommand(server), "ssh-keygen -R 203.0.113.7")
        server.port = 2222
        let notice = SSHServerCard.notice(for: .hostKeyChanged, server: server)
        let verify = try XCTUnwrap(notice.range(of: "先核实"))
        let command = try XCTUnwrap(notice.range(of: "ssh-keygen -R '[203.0.113.7]:2222'"))
        XCTAssertLessThan(verify.lowerBound, command.lowerBound)
    }

    func testStatusPrefersTheFailureOverAnOldReading() {
        XCTAssertEqual(SSHServerCard.status(reading: nil, failure: nil), .connecting)
        XCTAssertEqual(SSHServerCard.status(reading: reading(), failure: nil), .online)
        XCTAssertEqual(SSHServerCard.status(reading: reading(), failure: .timedOut), .failed)
    }

    func testPageSummaryAccountsForEveryServer() {
        XCTAssertEqual(VpsDetailView.summary(total: 3, online: 3, connecting: 0, failed: 0), "3 台 · 均在线")
        XCTAssertEqual(VpsDetailView.summary(total: 5, online: 2, connecting: 1, failed: 1),
                       "5 台 · 2 台在线 · 1 台连接中 · 1 台读取失败 · 1 台未运行")
    }

    // MARK: - 轮询成对

    func testPollingStartsAndStopsInPairs() {
        var starts = 0, stops = 0
        var polling: PagePolling? = PagePolling()
        func update(_ visible: Bool) { polling?.update(visible: visible, start: { starts += 1 }, stop: { stops += 1 }) }
        update(false)
        XCTAssertEqual([starts, stops], [0, 0], "没开始过就不能停")
        update(true); update(true)
        XCTAssertEqual([starts, stops], [1, 0])
        update(false); update(false)
        XCTAssertEqual([starts, stops], [1, 1])
        update(true)
        polling = nil
        XCTAssertEqual([starts, stops], [2, 2], "页面直接被释放时也要停")
    }

    // MARK: - 表单

    func testEditingConnectionDetailsMakesTheTestResultStale() {
        var finish: ((Result<SSHReading, SSHFailure>) -> Void)?
        let operation = CancellableOperation()
        let model = SSHServerEditorModel(server: server, runTest: { _, done in finish = done; return operation },
                                         onSave: { _ in })
        model.startTest()
        XCTAssertEqual(model.test, .running)
        finish?(.success(reading()))
        XCTAssertEqual(model.test, .passed(hostname: "web-1", os: "Ubuntu 26.04.1 LTS"))
        model.draft.name = "new name"
        XCTAssertNotEqual(model.test, .stale, "名称不影响连接")
        model.draft.host = "203.0.113.8"
        XCTAssertEqual(model.test, .stale)

        model.startTest()
        model.portText = "2222"
        XCTAssertEqual(model.test, .stale)
        XCTAssertTrue(operation.isCancelled)
        finish?(.failure(.timedOut))
        XCTAssertEqual(model.test, .stale, "作废的测试晚到了也不能显示")
    }

    func testClosingTheEditorCancelsARunningTest() {
        let operation = CancellableOperation()
        var model: SSHServerEditorModel? = SSHServerEditorModel(server: server, runTest: { _, _ in operation },
                                                                onSave: { _ in })
        model?.startTest()
        model = nil
        XCTAssertTrue(operation.isCancelled)
    }

    func testSavedServerKeepsOnlyTheSecretsItsLoginMethodUses() {
        var draft = server
        (draft.auth, draft.password, draft.keyPath, draft.passphrase) = (.key, "secret", " ~/.ssh/id_demo ", "phrase")
        var saved: SSHServer?
        let model = SSHServerEditorModel(server: draft, runTest: { _, _ in CancellableOperation() }, onSave: { saved = $0 })
        model.portText = "2222"
        XCTAssertTrue(model.save())
        XCTAssertEqual(saved?.port, 2222)
        XCTAssertEqual(saved?.password, "")
        XCTAssertEqual(saved?.keyPath, NSHomeDirectory() + "/.ssh/id_demo")
        XCTAssertEqual(saved?.passphrase, "phrase")
        model.draft.auth = .password
        XCTAssertEqual(model.server.password, "secret")
        XCTAssertEqual(model.server.keyPath + model.server.passphrase, "")
    }

    func testSavingNeedsHostUserAndPortAndReportsTheReason() {
        let model = SSHServerEditorModel(server: SSHServer(name: "", host: " ", user: "demo"),
                                         runTest: { _, _ in CancellableOperation() },
                                         onSave: { _ in throw SSHFailure.invalid("地址不合法") })
        XCTAssertFalse(model.complete)
        model.draft.host = "203.0.113.7"
        XCTAssertTrue(model.complete)
        for port in ["", "0", "65536", "ssh"] {
            model.portText = port
            XCTAssertFalse(model.complete, port)
        }
        model.portText = "22"
        XCTAssertFalse(model.save())
        XCTAssertEqual(model.saveError, "地址不合法")
        model.draft.host = "203.0.113.8"
        XCTAssertNil(model.saveError)
    }

    func testLoginLabelOnlyTellsApartEntriesForTheSameServer() {
        var key = server
        (key.id, key.auth) = ("key", .key)
        var password = server
        (password.id, password.auth) = ("password", .password)
        XCTAssertNil(key.loginLabel(among: [key]))
        XCTAssertEqual(key.loginLabel(among: [key, password]), "私钥")
        XCTAssertEqual(password.loginLabel(among: [key, password]), "密码")
        for change in [{ $0.host = "203.0.113.8" }, { $0.port = 2222 }, { $0.user = "root" }] as [(inout SSHServer) -> Void] {
            var other = password
            change(&other)
            XCTAssertNil(key.loginLabel(among: [key, other]))
        }
    }

    // MARK: - 渲染

    @MainActor
    func testCardFitsTheNarrowestColumnInEveryState() {
        var long = server
        long.name = String(repeating: "production-database-", count: 6)
        long.host = String(repeating: "very-long-host.", count: 8) + "example.com"
        var sparse = reading()
        (sparse.load, sparse.cpuPercent, sparse.uptimeSeconds) = ([], nil, nil)
        (sparse.memory, sparse.swap, sparse.disk, sparse.network, sparse.diskIO) = (nil, nil, nil, nil, nil)
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            for server in [server, long] {
                for (reading, failure) in [(nil, nil), (reading(), nil), (sparse, nil)]
                    + allFailures.flatMap({ [(nil, $0), (reading(), $0)] }) as [(SSHReading?, SSHFailure?)] {
                    let card = SSHServerCard(server: server, reading: reading, failure: failure, theme: PanelTheme(.light),
                                             loginLabel: tr("私钥", "Private key"))
                    let size = NSHostingController(rootView: card).sizeThatFits(in: NSSize(width: 280, height: 2_000))
                    XCTAssertLessThanOrEqual(size.width, 280.5)
                    XCTAssertGreaterThan(size.height, 60)
                }
            }
        }
    }

    @MainActor
    func testEditorShowsTheFieldsOfTheChosenLoginMethod() {
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            var heights: [CGFloat] = []
            for auth in SSHServer.Auth.allCases {
                var draft = server
                draft.auth = auth
                let host = NSHostingView(rootView: SSHServerEditor(
                    model: SSHServerEditorModel(server: draft, runTest: { _, _ in CancellableOperation() }, onSave: { _ in }),
                    isNew: true, theme: PanelTheme(.light), onClose: {}))
                host.frame.size = host.fittingSize
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(host.fittingSize.width, 480)
                XCTAssertEqual(host.descendants.contains { $0 is NSSecureTextField }, auth != .automatic)
                heights.append(host.fittingSize.height)
            }
            XCTAssertLessThan(heights[0], heights[1])
        }
    }

    @MainActor
    func testEmptyPageOffersToAddAServer() {
        let kiwi = KiwiVMMonitor(credentials: []) { _ in nil }
        let page = VpsDetailView(monitor: kiwi, theme: PanelTheme(.light), onRename: { _, _ in }, onOpenSettings: {},
                                 layout: .regular, onBack: {})
        for width in [554.0, 1200] {
            let host = NSHostingView(rootView: page)
            host.frame.size = NSSize(width: width, height: 500)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, width)
        }
    }

    /// 只有 SSH 服务器、没配 KiwiVM 时，页面不能还说「尚未配置服务器」
    func testPageWithOnlySSHServersIsNotEmpty() throws {
        struct NoReply: SSHTransport {
            func run(_ script: String, on server: SSHServer, timeout: TimeInterval,
                     operation: CancellableOperation?) -> Result<Data, SSHFailure> { .failure(.unreachable) }
        }
        let ssh = SSHServerMonitor(transport: NoReply())
        try ssh.save(server)
        let page = VpsDetailView(monitor: KiwiVMMonitor(credentials: []) { _ in nil }, ssh: ssh, theme: PanelTheme(.light), onRename: { _, _ in }, onBack: {})
        XCTAssertNil(page.emptyStateTitle)
        XCTAssertEqual(page.headerSubtitle, VpsDetailView.summary(total: 1, online: 0, connecting: 1, failed: 0))
    }
}
