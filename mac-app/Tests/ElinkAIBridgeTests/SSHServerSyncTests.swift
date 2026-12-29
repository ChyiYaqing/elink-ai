import XCTest
@testable import ElinkAIBridge

/// 服务器随账户同步。云端是模拟的，规则与 elink-cloud 一致；登录信息全部是假的。
final class SSHServerSyncTests: XCTestCase {
    /// 同一条记录只收更高的版本，按写入顺序取，只给订阅了的流。
    private final class Cloud {
        struct Upload: Decodable { let cursor: Int64; let records: [CloudRecord]; let streams: [String]? }
        struct Reply: Encodable {
            let supported_streams: [String]?
            let cursor: Int64
            let records: [CloudRecord]
            let has_more: Bool
        }
        private let lock = NSLock()
        private(set) var seq: Int64 = 0
        private(set) var stored: [String: (seq: Int64, record: CloudRecord)] = [:]
        var pageSize = 256
        var loseReplies = 0
        var supportsStreams = true

        func handle(_ request: URLRequest) throws -> (Int, String) {
            lock.lock()
            defer { lock.unlock() }
            let upload = try JSONDecoder().decode(Upload.self, from: CloudAPIStub.rawBody(request))
            if !supportsStreams, upload.records.contains(where: { $0.stream != nil }) { return (404, "") }
            if upload.cursor > seq { return (400, #"{"error":"invalid_request","field":"cursor"}"#) }
            for record in upload.records where record.revision > stored[record.recordID]?.record.revision ?? 0 {
                seq += 1
                stored[record.recordID] = (seq, record)
            }
            if !upload.records.isEmpty, loseReplies > 0 {
                loseReplies -= 1
                throw URLError(.networkConnectionLost)
            }
            let wanted = Set(supportsStreams ? upload.streams ?? [] : [])
            let all = stored.values.filter { $0.seq > upload.cursor && ($0.record.stream.map(wanted.contains) ?? true) }
                .sorted { $0.seq < $1.seq }
            let page = all.prefix(pageSize)
            let reply = Reply(supported_streams: supportsStreams && upload.streams != nil ? ["sessions", "history"] : nil,
                              cursor: page.last?.seq ?? upload.cursor, records: page.map(\.record), has_more: all.count > page.count)
            return (200, String(decoding: try JSONEncoder().encode(reply), as: UTF8.self))
        }

        func wipe() { (seq, stored) = (0, [:]) }
    }

    private let cloud = Cloud()
    private let session = CloudSession(email: "fixture@gmail.com", token: "token", secret: .generate(timezone: "UTC"))
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("elink-server-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        CloudAPIStub.handler = { [cloud] in try cloud.handle($0) }
    }

    override func tearDown() {
        CloudAPIStub.handler = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private struct Mac {
        let usage: UsageStore
        var servers: SSHServerStore { SSHServerStore(store: usage) }
    }

    private func mac(_ name: String) -> Mac {
        let usage = UsageStore(path: ":memory:")
        usage.configureClusterStorage(nodeID: name, nodeName: name, aggregationEnabled: true)
        return Mac(usage: usage)
    }

    private func sync(_ macs: Mac..., as other: CloudSession? = nil) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudAPIStub.self]
        for mac in macs {
            _ = try await CloudSync(store: mac.usage, api: CloudAPI(session: URLSession(configuration: configuration)))
                .run(session: other ?? session, epoch: mac.usage.clusterDataEpoch(), live: nil)
        }
    }

    private func signIn(_ mac: Mac, from old: ClusterCredentials? = nil, to session: CloudSession?) throws -> ClusterCredentials {
        let empty = ClusterCredentials(nodeID: "a", nodeName: "a", clusterID: nil, clusterSecret: nil, timezone: nil, cloud: nil)
        let next = ClusterCredentials(nodeID: "a", nodeName: "a", clusterID: nil, clusterSecret: nil, timezone: nil,
                                      cloud: session.map { .active($0) } ?? old?.cloud.map { .signedOut($0.owner) })
        try mac.usage.saveCloudCredentials(next, replacing: old ?? empty)
        return next
    }

    private func server(_ name: String, host: String = "203.0.113.7", password: String = "fake-password") -> SSHServer {
        SSHServer(name: name, host: host, user: "demo", auth: .password, password: password, hostKeys: "ssh-ed25519 AAAA")
    }

    private func key(_ name: String) throws -> String {
        let file = directory.appendingPathComponent(name)
        try Data("fake".utf8).write(to: file)
        return file.path
    }

    // MARK: - 收发

    func testAnotherMacGetsTheServerWithItsPasswordAndLaterChanges() async throws {
        let a = mac("a"), b = mac("b")
        var web = try a.servers.save(server("web"))
        try await sync(a, b)
        XCTAssertEqual(b.servers.load(), [web])

        web.password = "fake-changed"
        try b.servers.save(web)
        try await sync(b, a)
        XCTAssertEqual(a.servers.load(), [web])

        try a.servers.remove(id: web.id)
        try await sync(a, b)
        XCTAssertEqual(b.servers.load(), [])
        try await sync(a, b)
        XCTAssertEqual(a.servers.load() + b.servers.load(), [])
    }

    func testCloudSeesNeitherAddressNorPassword() async throws {
        let a = mac("a")
        let web = try a.servers.save(server("web"))
        try await sync(a)
        let record = try XCTUnwrap(cloud.stored.values.first?.record)
        XCTAssertEqual(cloud.stored.count, 1)
        XCTAssertEqual(record.stream, "servers")
        let raw = Data(base64Encoded: record.sealed)!
        for secret in [web.password, web.host, web.id] {
            XCTAssertNil(raw.range(of: Data(secret.utf8)))
            XCTAssertFalse(record.recordID.contains(secret))
        }
    }

    func testNothingIsSentAgainWhenNothingChanged() async throws {
        let a = mac("a")
        try a.servers.save(server("web"))
        try await sync(a)
        XCTAssertEqual(try a.usage.prepareSSHServers(owner: SSHServerSync.owner(of: session), ifEpoch: a.usage.clusterDataEpoch()), [])
    }

    func testLostReplyIsSentAgain() async throws {
        let a = mac("a"), b = mac("b")
        let web = try a.servers.save(server("web"))
        cloud.loseReplies = 1
        do { try await sync(a); XCTFail("应当失败") } catch {}
        try await sync(a, b)
        XCTAssertEqual(b.servers.load(), [web])
    }

    func testLaterEditWinsWhicheverMacSyncsFirst() async throws {
        let a = mac("a"), b = mac("b")
        var web = try a.servers.save(server("web"))
        try await sync(a, b)
        web.name = "earlier"
        try a.servers.save(web)
        try await Task.sleep(nanoseconds: 5_000_000)
        web.name = "later"
        try b.servers.save(web)
        try await sync(b, a, b)
        XCTAssertEqual(a.servers.load().map(\.name) + b.servers.load().map(\.name), ["later", "later"])
    }

    /// 从没有这项功能的版本升级：游标早已走过去，列表里的服务器也没有同步状态。
    func testUpgradePullsFromTheStartAndUploadsExistingServers() async throws {
        let a = mac("a"), b = mac("b")
        let web = try a.servers.save(server("web"))
        try await sync(a)
        let old = server("old", host: "203.0.113.8")
        XCTAssertTrue(b.usage.saveSSHServersData(try JSONEncoder().encode([old])))
        try b.usage.applyCloudPage(cursor: cloud.seq, snapshots: [], live: [], acknowledged: [], ifEpoch: b.usage.clusterDataEpoch())
        try await sync(b, a)
        XCTAssertEqual(Set(b.servers.load().map(\.id)), [web.id, old.id])
        XCTAssertEqual(Set(a.servers.load().map(\.id)), [web.id, old.id])
        XCTAssertEqual(try b.usage.cloudPending(ifEpoch: b.usage.clusterDataEpoch()).cursor, cloud.seq, "只从头拉一次")
    }

    func testManyServersAcrossSmallPages() async throws {
        let a = mac("a"), b = mac("b")
        for index in 1...20 { try a.servers.save(server("s\(index)", host: "203.0.113.\(index)")) }
        cloud.pageSize = 3
        try await sync(a, b)
        XCTAssertEqual(Set(b.servers.load().map(\.host)), Set(a.servers.load().map(\.host)))
        XCTAssertEqual(b.servers.load().count, 20)
    }

    // MARK: - 合并

    func testSameServerSetUpOnBothMacsBecomesOne() async throws {
        let a = mac("a"), b = mac("b")
        try a.servers.save(server("web"))
        try b.servers.save(server("我的服务器"))
        try b.servers.save(server("other password", password: "fake-other"))
        try await sync(a, b, a, b)
        XCTAssertEqual(a.servers.load().count, 2, "密码不同的不合并，免得丢掉能用的那个")
        XCTAssertEqual(Set(a.servers.load().map(\.id)), Set(b.servers.load().map(\.id)))
    }

    /// 两台都先上传了，再各自发现重复。
    func testDuplicatesUploadedByBothMacsConverge() async throws {
        let owner = SSHServerSync.owner(of: session)
        for swap in [false, true] {
            var one = server("one"), two = server("two")
            (one.id, two.id) = swap ? ("2", "1") : ("1", "2")
            var states = [SSHServerSync.State(), .init()], rows = [[one], [two]]
            let first = states[0].pending(rows[0], owner: owner), second = states[1].pending(rows[1], owner: owner)
            _ = states[0].apply(second, to: &rows[0], owner: owner)
            _ = states[1].apply(first, to: &rows[1], owner: owner)
            let fromA = states[0].pending(rows[0], owner: owner), fromB = states[1].pending(rows[1], owner: owner)
            _ = states[0].apply(fromB, to: &rows[0], owner: owner)
            _ = states[1].apply(fromA, to: &rows[1], owner: owner)
            XCTAssertEqual(rows.map { $0.map(\.id) }, [["1"], ["1"]])
        }
    }

    // MARK: - 私钥

    func testKeyFileStaysOnEachMac() async throws {
        let a = mac("a"), b = mac("b")
        var web = SSHServer(name: "web", host: "203.0.113.7", user: "demo", auth: .key, keyPath: try key("a-key"), passphrase: "fake-a",
                            hostKeys: "ssh-ed25519 AAAA")
        web = try a.servers.save(web)
        try await sync(a)
        try FileManager.default.removeItem(atPath: web.keyPath)
        try await sync(b)
        var received = try XCTUnwrap(b.servers.load().first)
        XCTAssertEqual(received.keyPath, web.keyPath, "这台没有私钥也要列出来，由用户选一次")

        received.keyPath = try key("b-key")
        received.passphrase = "fake-b"
        try b.servers.save(received)
        try Data("fake".utf8).write(to: URL(fileURLWithPath: web.keyPath))
        try await sync(b, a)
        XCTAssertEqual(a.servers.load(), [web], "a 自己的私钥和口令还能用，不换成 b 的")

        web.name = "renamed"
        try a.servers.save(web)
        try await sync(a, b)
        XCTAssertEqual(b.servers.load().map(\.name), ["renamed"])
        XCTAssertEqual(b.servers.load().map(\.passphrase), ["fake-b"])
    }

    func testKeyPathInTheHomeFolderFollowsEachUser() throws {
        var state = SSHServerSync.State()
        let web = SSHServer(name: "web", host: "203.0.113.7", user: "demo", auth: .key, keyPath: NSHomeDirectory() + "/.ssh/none",
                            hostKeys: "ssh-ed25519 AAAA")
        let record = try XCTUnwrap(state.pending([web], owner: "o").first)
        XCTAssertEqual(record.server?.keyPath, "~/.ssh/none")
        var other = SSHServerSync.State(), rows: [SSHServer] = []
        _ = other.apply([.init(id: web.id, revision: 9, server: record.server)], to: &rows, owner: "o")
        XCTAssertEqual(rows, [web])
    }

    // MARK: - 开关与账户

    func testTurningItOffKeepsServersAndDoesNotTouchOtherMacs() async throws {
        let a = mac("a"), b = mac("b")
        let web = try a.servers.save(server("web"))
        try await sync(a, b)
        try b.usage.setCloudServerSyncEnabled(false, owner: SSHServerSync.owner(of: session))
        XCTAssertFalse(b.usage.cloudServerSyncEnabled)
        XCTAssertEqual(b.servers.load(), [web])
        try b.servers.remove(id: web.id)
        try b.servers.save(server("private", host: "203.0.113.9"))
        try await sync(b, a)
        XCTAssertEqual(a.servers.load(), [web])

        try b.usage.setCloudServerSyncEnabled(true, owner: SSHServerSync.owner(of: session))
        try await sync(b, a)
        XCTAssertEqual(Set(b.servers.load().map(\.name)), ["web", "private"], "关闭期间删掉的从云端补回")
        XCTAssertEqual(Set(a.servers.load().map(\.name)), ["web", "private"])
    }

    func testServersOfOneAccountAreNotUploadedToAnother() async throws {
        let other = CloudSession(email: "other@gmail.com", token: "token-2", secret: .generate(timezone: "UTC"))
        let a = mac("a")
        let first = try signIn(a, to: session)
        try a.servers.save(server("mine"))
        try await sync(a)
        let out = try signIn(a, from: first, to: nil)
        XCTAssertEqual(a.servers.load().map(\.name), ["mine"], "退出账户后仍能用")
        let second = try signIn(a, from: out, to: other)
        cloud.wipe()
        try await sync(a, as: other)
        XCTAssertTrue(cloud.stored.isEmpty)
        XCTAssertEqual(a.servers.load().map(\.name), ["mine"])

        // 换回来，而且云端已经清空（忘记密码重置后密钥也换了）：从本机补传
        let reset = CloudSession(email: session.email, token: "token-3", secret: .generate(timezone: "UTC"))
        _ = try signIn(a, from: second, to: reset)
        try await sync(a, as: reset)
        XCTAssertEqual(cloud.stored.count, 1)
    }

    func testRestoredCloudIsRefilled() async throws {
        let a = mac("a"), b = mac("b")
        let web = try a.servers.save(server("web"))
        try await sync(a)
        cloud.wipe()
        try await sync(a, b)
        XCTAssertEqual(b.servers.load(), [web])
    }

    func testOldCloudServerIsLeftAlone() async throws {
        cloud.supportsStreams = false
        let a = mac("a")
        try a.servers.save(server("web"))
        try await sync(a)
        XCTAssertTrue(cloud.stored.isEmpty)
    }

    /// 换账户后切换开关，不能把上一个账户的服务器解绑了传给现在这个。
    func testTogglingOnlyUnbindsTheCurrentAccount() {
        var state = SSHServerSync.State(entries: ["a": .init(owner: "A", revision: 1, synced: true)])
        state.pause(owner: "B")
        XCTAssertEqual(state.entries["a"]?.paused, false)
        // 在 A 下关闭，换到 B 再打开
        state.pause(owner: "A")
        var row = server("a")
        row.id = "a"
        XCTAssertEqual(state.pending([row], owner: "B"), [])
        XCTAssertEqual(state.pending([row], owner: "A").map(\.id), ["a"])
    }

    /// 在 B 账户下关掉，再回到 A：A 的服务器没有逐条暂停，但开关是关的，删除只算本机的。
    func testDeletingWhileOffNeverReachesOtherMacs() async throws {
        let a = mac("a"), b = mac("b")
        let web = try a.servers.save(server("web"))
        try await sync(a, b)
        try b.usage.setCloudServerSyncEnabled(false, owner: "another account")
        try b.servers.remove(id: web.id)
        try b.usage.setCloudServerSyncEnabled(true, owner: SSHServerSync.owner(of: session))
        try await sync(b, a)
        XCTAssertEqual(a.servers.load(), [web])
        XCTAssertEqual(b.servers.load(), [web])
    }

    func testDeletionMadeBeforeTurningItOffStillReachesTheCloud() async throws {
        let a = mac("a"), b = mac("b"), owner = SSHServerSync.owner(of: session)
        let web = try a.servers.save(server("web"))
        try await sync(a, b)
        try b.servers.remove(id: web.id)
        try b.usage.setCloudServerSyncEnabled(false, owner: owner)
        try b.usage.setCloudServerSyncEnabled(true, owner: owner)
        try await sync(b, a)
        XCTAssertEqual(a.servers.load() + b.servers.load(), [])
    }

    // MARK: - 合并时不丢东西

    func testMergedServerInheritsTheLocalKey() throws {
        let mine = try key("mine")
        func web(_ id: String, _ path: String) -> SSHServer {
            SSHServer(id: id, name: id, host: "203.0.113.7", user: "demo", auth: .key, keyPath: path, passphrase: path == mine ? "fake" : "")
        }
        var state = SSHServerSync.State(entries: ["2": .init(owner: "o", revision: 5, synced: true)]), rows = [web("2", mine)]
        XCTAssertTrue(state.apply([.init(id: "2", revision: 6, server: nil), .init(id: "1", revision: 1, server: web("1", "/none"))],
                                  to: &rows, owner: "o"))
        XCTAssertEqual(rows.map(\.id) + rows.map(\.keyPath) + rows.map(\.passphrase), ["1", mine, "fake"])
    }

    /// 删掉旧的又新加了同一台：不能把新的当重复项一起删掉。
    func testReplacedServerSurvivesTheDeletionOfTheOldOne() {
        var old = server("old"), new = server("new")
        (old.id, new.id) = ("1", "2")
        var state = SSHServerSync.State(entries: ["1": .init(owner: "o", revision: 5, synced: true)]), rows = [old]
        _ = state.apply([.init(id: "1", revision: 6, server: nil), .init(id: "2", revision: 1, server: new)], to: &rows, owner: "o")
        XCTAssertEqual(rows.map(\.id), ["2"])
        XCTAssertEqual(state.pending(rows, owner: "o"), [])
    }

    func testSameMillisecondTakesWhatTheCloudAccepted() {
        var mine = server("mine"), theirs = server("theirs")
        (mine.id, theirs.id) = ("1", "1")
        var state = SSHServerSync.State(entries: ["1": .init(owner: "o", revision: 5)]), rows = [mine]
        XCTAssertTrue(state.apply([.init(id: "1", revision: 5, server: theirs)], to: &rows, owner: "o"))
        XCTAssertEqual(rows, [theirs])
    }

    func testMergingDoesNotReplaceThisMacsPassphrase() throws {
        let shared = try key("id")
        func web(_ id: String, _ passphrase: String) -> SSHServer {
            SSHServer(id: id, name: id, host: "203.0.113.7", user: "demo", auth: .key, keyPath: shared, passphrase: passphrase)
        }
        for (mine, theirs) in [("1", "2"), ("2", "1")] {
            var state = SSHServerSync.State(), rows = [web(mine, "fake-mine")]
            _ = state.apply([.init(id: theirs, revision: 9, server: web(theirs, "fake-theirs"))], to: &rows, owner: "o")
            XCTAssertEqual(rows.map(\.id) + rows.map(\.passphrase), ["1", "fake-mine"])
        }
    }

    // MARK: - 主机密钥

    func testNewPasswordFromAnotherMacIsNotSentToAnUnverifiedHost() {
        var mine = server("web"), theirs = mine
        (mine.hostKeys, theirs.hostKeys) = (nil, nil)
        for (password, expected) in [(mine.password, nil), ("fake-new", "")] as [(String, String?)] {
            theirs.password = password
            var state = SSHServerSync.State(), rows = [mine]
            _ = state.apply([.init(id: mine.id, revision: 9, server: theirs)], to: &rows, owner: "o")
            XCTAssertEqual(rows.map(\.hostKeys), [expected])
        }
    }

    func testTestingAnUnverifiedServerKeepsTheCheck() async throws {
        final class Seen: SSHTransport {
            var keys: [String?] = []
            func run(_ script: String, on server: SSHServer, timeout: TimeInterval,
                     operation: CancellableOperation?) -> Result<Data, SSHFailure> {
                keys.append(server.hostKeys)
                return .failure(.hostKeyUnverified)
            }
        }
        let b = mac("b"), seen = Seen()
        var web = server("web")
        web.hostKeys = ""
        XCTAssertTrue(b.usage.saveSSHServersData(try JSONEncoder().encode([web])))
        let monitor = await MainActor.run { SSHServerMonitor(store: b.servers, transport: seen) }
        await MainActor.run { monitor.refresh() }
        for _ in 0..<200 where await MainActor.run(body: { monitor.failures.isEmpty }) { try await Task.sleep(nanoseconds: 5_000_000) }
        await withCheckedContinuation { done in
            DispatchQueue.main.async { monitor.test(web) { _ in done.resume() } }
        }
        XCTAssertEqual(seen.keys, ["", ""])

        // 改了端口而密码没动，仍按原来那台核对；换了密码就是用户新填的
        for (password, expected) in [(web.password, ""), ("fake-new", nil)] as [(String, String?)] {
            var edited = web
            (edited.port, edited.password) = (2222, password)
            await withCheckedContinuation { done in
                DispatchQueue.main.async { monitor.test(edited) { _ in done.resume() } }
            }
            XCTAssertEqual(seen.keys.last, expected)
        }
    }

    func testReceivedPasswordWaitsForAVerifiedHostKey() async throws {
        final class Recorder: SSHTransport {
            func run(_ script: String, on server: SSHServer, timeout: TimeInterval,
                     operation: CancellableOperation?) -> Result<Data, SSHFailure> {
                server.hostKeys == "" ? .failure(.hostKeyUnverified)
                    : .success(Data("system=Linux\n".utf8))
            }
            func hostKeys(of server: SSHServer) -> String? { "ssh-ed25519 BBBB" }
        }
        let a = mac("a"), b = mac("b")
        var web = server("web")
        web.hostKeys = nil
        web = try a.servers.save(web)
        try await sync(a, b)
        XCTAssertEqual(b.servers.load().map(\.hostKeys), [""])
        XCTAssertTrue(try a.servers.record(hostKeys: "ssh-ed25519 BBBB", for: web))
        XCTAssertFalse(try a.servers.record(hostKeys: "ssh-ed25519 CCCC", for: web), "已经变过的不动")
        try await sync(a, b)
        XCTAssertEqual(b.servers.load().map(\.hostKeys), ["ssh-ed25519 BBBB"])

        // 只改名称不会丢掉核实过的公钥，换地址才重新记
        try await MainActor.run {
            let monitor = SSHServerMonitor(store: b.servers, transport: Recorder())
            var edited = try XCTUnwrap(monitor.servers.first)
            (edited.name, edited.hostKeys) = ("renamed", nil)
            try monitor.save(edited)
            XCTAssertEqual(b.servers.load().map(\.hostKeys), ["ssh-ed25519 BBBB"])
            edited.host = "203.0.113.30"
            try monitor.save(edited)
            XCTAssertEqual(b.servers.load().map(\.hostKeys), [nil])
        }
    }

    func testLongNamesSavedEarlierStillConnect() throws {
        var web = server(String(repeating: "长", count: 400))
        XCTAssertNoThrow(try SSHServerStore.validated(web))
        XCTAssertThrowsError(try mac("a").servers.save(web))
        web.name = String(repeating: "长", count: 100)
        XCTAssertNoThrow(try mac("a").servers.save(web))
    }

    // MARK: - 坏数据

    func testUnreadableRecordsAreSkipped() async throws {
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        let a = mac("a"), b = mac("b")
        let web = try a.servers.save(server("web"))
        try await sync(a)
        let id = cipher.recordID(.server(id: "future"))
        let sealed = try cipher.seal(Data(#"{"server":{"record":{"id":"future","revision":5,"server":{"auth":"new"}}}}"#.utf8), recordID: id, revision: 5)
        let bad = try JSONSerialization.data(withJSONObject: ["cursor": cloud.seq, "streams": ["servers"],
            "records": [["record_id": id, "revision": 5, "sealed": sealed, "stream": "servers"]]])
        var request = URLRequest(url: URL(string: "https://example.invalid/v1/sync/streams")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bad
        XCTAssertEqual(try cloud.handle(request).0, 200)
        XCTAssertEqual(cloud.stored.count, 2)
        try await sync(b)
        XCTAssertEqual(b.servers.load(), [web])
    }

    func testUnsafeServerIsRejectedAndCorruptListIsNotOverwritten() throws {
        var state = SSHServerSync.State(), rows: [SSHServer] = []
        var bad = server("bad", host: "-oProxyCommand=x")
        bad.id = "bad"
        XCTAssertFalse(state.apply([.init(id: "bad", revision: 5, server: bad)], to: &rows, owner: "o"))
        XCTAssertTrue(rows.isEmpty)

        let a = mac("a"), corrupt = Data("broken".utf8)
        XCTAssertTrue(a.usage.saveSSHServersData(corrupt))
        XCTAssertFalse(try a.usage.cloudPending(ifEpoch: a.usage.clusterDataEpoch()).serversEnabled)
        XCTAssertThrowsError(try a.usage.applyCloudPage(
            cursor: 9, snapshots: [], live: [], servers: [.init(id: "x", revision: 1, server: nil)], serverOwner: "o",
            acknowledged: [], ifEpoch: a.usage.clusterDataEpoch()))
        XCTAssertEqual(a.usage.sshServersData(), corrupt)
    }

    // MARK: - 界面

    func testMonitorShowsServersThatArriveWhileRunning() async throws {
        struct NoReply: SSHTransport {
            func run(_ script: String, on server: SSHServer, timeout: TimeInterval,
                     operation: CancellableOperation?) -> Result<Data, SSHFailure> { .failure(.unreachable) }
        }
        let a = mac("a"), b = mac("b")
        var web = try a.servers.save(server("web"))
        let monitor = await MainActor.run { SSHServerMonitor(store: b.servers, transport: NoReply()) }
        func wait(_ expected: [SSHServer]) async throws {
            for _ in 0..<100 where await MainActor.run(body: { monitor.servers }) != expected {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let shown = await MainActor.run { monitor.servers }
            XCTAssertEqual(shown, expected)
        }
        try await sync(a, b)
        try await wait([web])
        web.host = "203.0.113.20"
        try a.servers.save(web)
        try await sync(a, b)
        try await wait([web])
        try a.servers.remove(id: web.id)
        try await sync(a, b)
        try await wait([])
    }
}
