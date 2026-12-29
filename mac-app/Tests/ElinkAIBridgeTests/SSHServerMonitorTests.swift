import XCTest
@testable import ElinkAIBridge

/// 轮询、退避和取消。用假的连接和内存里的列表，不碰网络和数据库。
final class SSHServerMonitorTests: XCTestCase {
    private final class FakeTransport: SSHTransport {
        private let lock = NSLock()
        private var running: [String: Int] = [:]
        private var started: [SSHServer] = []
        private var peak = 0
        private var overlapped = false
        private var usedMainThread = false
        private var timeouts: Set<TimeInterval> = []
        private var results: [String: Result<Data, SSHFailure>] = [:]
        private var gates: [String: DispatchSemaphore] = [:]

        /// 按主机名设定结果；没设定的都成功
        func answer(_ host: String, _ result: Result<Data, SSHFailure>) { lock.withLock { results[host] = result } }
        /// 这台一直卡住，直到 `release` 或被取消
        func hang(_ host: String) { lock.withLock { gates[host] = DispatchSemaphore(value: 0) } }
        func release(_ host: String) { lock.withLock { gates.removeValue(forKey: host) }?.signal() }

        var calls: [SSHServer] { lock.withLock { started } }
        func count(_ host: String) -> Int { calls.filter { $0.host == host }.count }
        var maxConcurrent: Int { lock.withLock { peak } }
        var active: Int { lock.withLock { running.values.reduce(0, +) } }
        var sawOverlap: Bool { lock.withLock { overlapped } }
        var sawMainThread: Bool { lock.withLock { usedMainThread } }
        var seenTimeouts: Set<TimeInterval> { lock.withLock { timeouts } }

        func run(_ script: String, on server: SSHServer, timeout: TimeInterval,
                 operation: CancellableOperation?) -> Result<Data, SSHFailure> {
            let gate = lock.withLock { () -> DispatchSemaphore? in
                started.append(server)
                running[server.id, default: 0] += 1
                overlapped = overlapped || running[server.id]! > 1
                peak = max(peak, running.values.reduce(0, +))
                usedMainThread = usedMainThread || Thread.isMainThread
                timeouts.insert(timeout)
                return gates[server.host]
            }
            if let gate {
                operation?.addCleanup { gate.signal() }
                gate.wait()
                gate.signal()
            }
            return lock.withLock {
                running[server.id]! -= 1
                return results[server.host] ?? .success(Data(SSHProbeTests.ubuntu.utf8))
            }
        }
    }

    private let transport = FakeTransport()
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private lazy var monitor = SSHServerMonitor(transport: transport, interval: 3600) { [unowned self] in now }

    private func server(_ name: String) -> SSHServer {
        SSHServer(id: name, name: name, host: "\(name).example", user: "root")
    }

    private func wait(_ message: String, until condition: @escaping () -> Bool,
                      file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    /// 给「不该发生」的事一点发生的机会
    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

    private func add(_ names: String...) throws {
        for name in names {
            let before = transport.count("\(name).example")
            try monitor.save(server(name))
            wait("\(name) 保存后读一次") { [transport] in
                transport.count("\(name).example") == before + 1 && transport.active == 0
            }
            settle()
        }
    }

    // MARK: - 轮询

    func testReadsOffTheMainThreadAndPublishesOnIt() throws {
        try add("a")
        XCTAssertEqual(monitor.servers.map(\.id), ["a"])
        XCTAssertEqual(monitor.readings["a"]?.hostname, "web-1")
        XCTAssertEqual(monitor.readings["a"]?.fetchedAt, now)
        XCTAssertFalse(transport.sawMainThread)
        XCTAssertEqual(transport.seenTimeouts, [15])
    }

    func testStartIsCountedAndSkipsFreshReadings() throws {
        try add("a")
        monitor.start()
        monitor.start()
        settle()
        XCTAssertEqual(transport.count("a.example"), 1, "刚读过，不重复读")
        monitor.stop()
        monitor.stop()
        monitor.stop()

        now += 6
        monitor.start()
        wait("读数旧了要马上补一次") { [transport] in transport.count("a.example") == 2 }
        monitor.start()
        settle()
        XCTAssertEqual(transport.count("a.example"), 2, "第二个窗口不额外触发")
        monitor.stop()
        monitor.stop()
    }

    func testTimerPollsOnlyWhileStarted() throws {
        let monitor = SSHServerMonitor(transport: transport, interval: 0.05) { [unowned self] in now }
        try monitor.save(server("a"))
        monitor.start()
        monitor.start()
        monitor.stop()
        wait("还有一个窗口开着") { [transport] in transport.count("a.example") >= 3 }
        monitor.stop()
        wait("停下") { [transport] in transport.active == 0 }
        settle()
        let count = transport.count("a.example")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(transport.count("a.example"), count)
        XCTAssertFalse(transport.sawOverlap)
    }

    func testMonitorIsReleasedWhileStarted() throws {
        transport.hang("a.example")
        weak var released: SSHServerMonitor?
        try autoreleasepool {
            let monitor = SSHServerMonitor(transport: transport, interval: 0.05)
            released = monitor
            try monitor.save(server("a"))
            monitor.start()
            wait("开始读") { [transport] in transport.active == 1 }
        }
        wait("定时器和读取都不能持有它") { released == nil }
        wait("释放时取消读取") { [transport] in transport.active == 0 }
    }

    func testHungServerDelaysNobodyAndConcurrencyIsLimited() throws {
        transport.hang("a.example")
        for name in ["a", "b", "c", "d", "e", "f", "g"] { try monitor.save(server(name)) }
        wait("其余六台都有读数") { [monitor] in monitor.readings.count == 6 }
        XCTAssertNil(monitor.readings["a"])
        for name in ["b", "c", "d", "e", "f", "g"] { transport.hang("\(name).example") }
        monitor.refresh()
        wait("占满四个位置") { [transport] in transport.active == 4 }
        settle()
        XCTAssertEqual(transport.maxConcurrent, 4)
        XCTAssertEqual(transport.count("a.example"), 1, "还在读的那台不再排队")
        for name in ["a", "b", "c", "d", "e", "f", "g"] { transport.release("\(name).example") }
        wait("全部读完") { [monitor] in monitor.readings.count == 7 }
        XCTAssertFalse(transport.sawOverlap)
    }

    func testRatesUseThePreviousReadingUnlessItIsOld() throws {
        try add("a")
        now += 10
        monitor.refresh()
        wait("有速率") { [monitor] in monitor.readings["a"]?.network?.incomingPerSecond == 0 }
        now += 3600
        monitor.refresh()
        wait("一小时前的读数不能当基准") { [monitor, now] in
            monitor.readings["a"]?.fetchedAt == now && monitor.readings["a"]?.network?.incomingPerSecond == nil
        }
    }

    // MARK: - 失败与退避

    func testFailureKeepsTheReadingAndBacksOff() throws {
        try add("a")
        let reading = monitor.readings["a"]
        transport.answer("a.example", .failure(.unreachable))
        monitor.poll()
        wait("标明原因") { [monitor] in monitor.failures["a"] == .unreachable }
        XCTAssertEqual(monitor.readings["a"], reading)

        now += 29
        monitor.poll()
        settle()
        XCTAssertEqual(transport.count("a.example"), 2, "30 秒内不重试")
        now += 1
        transport.answer("a.example", .success(Data(SSHProbeTests.ubuntu.utf8)))
        monitor.poll()
        wait("恢复后清掉失败") { [monitor] in monitor.failures["a"] == nil }
        monitor.poll()
        wait("也不再退避") { [transport] in transport.count("a.example") == 4 }
    }

    func testBackoffGrowsToFiveMinutes() {
        let delays = [1, 2, 3, 4, 5, 5000].map {
            SSHServerMonitor.retryDate(after: .timedOut, failures: $0, now: now).timeIntervalSince(now)
        }
        XCTAssertEqual(delays, [30, 60, 120, 240, 300, 300])
    }

    func testCredentialFailuresWaitForTheUser() throws {
        for failure in [SSHFailure.authentication, .passphrase, .keyUnreadable, .hostKeyChanged] {
            transport.answer("a.example", .failure(failure))
            try add("a")
            let count = transport.count("a.example")
            now += 86400
            monitor.start()
            monitor.poll()
            settle()
            XCTAssertEqual(transport.count("a.example"), count, "\(failure) 不能自动重试")
            monitor.stop()
            monitor.refresh()
            wait("手动刷新可以") { [transport] in transport.count("a.example") == count + 1 && transport.active == 0 }
            settle()
        }
    }

    // MARK: - 取消与作废

    func testStopCancelsAndDropsTheReadInFlight() throws {
        transport.hang("a.example")
        monitor.start()
        try monitor.save(server("a"))
        wait("开始读") { [transport] in transport.active == 1 }
        monitor.stop()
        wait("连接被取消") { [transport] in transport.active == 0 }
        settle()
        XCTAssertTrue(monitor.readings.isEmpty)
        XCTAssertTrue(monitor.failures.isEmpty)
    }

    func testEditingDropsTheOldReadAndNeverOverlaps() throws {
        transport.hang("a.example")
        try monitor.save(server("a"))
        wait("开始读") { [transport] in transport.active == 1 }
        var edited = server("a")
        edited.host = "new.example"
        transport.answer("new.example", .failure(.unreachable))
        try monitor.save(edited)
        wait("只剩新地址的结果") { [monitor] in monitor.failures["a"] == .unreachable }
        XCTAssertNil(monitor.readings["a"], "旧地址的读数作废")
        XCTAssertEqual(transport.calls.map(\.host), ["a.example", "new.example"])
        XCTAssertFalse(transport.sawOverlap)
    }

    func testRemoveClearsEverything() throws {
        try add("a", "b")
        transport.hang("a.example")
        monitor.refresh()
        wait("开始读") { [transport] in transport.count("a.example") == 2 }
        try monitor.remove(id: "a")
        wait("结束") { [transport] in transport.active == 0 }
        settle()
        XCTAssertEqual(monitor.servers.map(\.id), ["b"])
        XCTAssertNil(monitor.readings["a"])
        XCTAssertNil(monitor.failures["a"])
    }

    // MARK: - 编辑

    func testRenameKeepsTheReadingAndLoginChangesClearIt() throws {
        try add("a", "b")
        transport.hang("a.example")
        var edited = server("a")
        edited.name = "新名字"
        try monitor.save(edited)
        XCTAssertEqual(monitor.servers.map(\.name), ["新名字", "b"], "顺序不变")
        XCTAssertNotNil(monitor.readings["a"])
        edited.port = 2222
        try monitor.save(edited)
        XCTAssertNil(monitor.readings["a"])
        XCTAssertNotNil(monitor.readings["b"])
        transport.release("a.example")
        wait("用新端口重读") { [monitor] in monitor.readings["a"] != nil }
    }

    func testTestNeitherSavesNorPublishes() {
        transport.answer("bad.example", .failure(.authentication))
        var results: [Result<SSHReading, SSHFailure>] = []
        monitor.test(server("a")) { results.append($0); XCTAssertTrue(Thread.isMainThread) }
        wait("成功") { results.count == 1 }
        monitor.test(server("bad")) { results.append($0) }
        wait("失败") { results.count == 2 }
        XCTAssertEqual(try? results[0].get().hostname, "web-1")
        XCTAssertEqual(results[1], .failure(.authentication))
        XCTAssertTrue(monitor.servers.isEmpty && monitor.readings.isEmpty && monitor.failures.isEmpty)
        XCTAssertFalse(transport.sawMainThread)
    }

    func testCancelledTestNeverCompletes() {
        transport.hang("a.example")
        let op = monitor.test(server("a")) { _ in XCTFail("取消后不能回调") }
        wait("开始") { [transport] in transport.active == 1 }
        op.cancel()
        wait("结束") { [transport] in transport.active == 0 }
        settle()
    }

    /// 写不进数据库时界面上的列表也不能变，否则重启后服务器会「消失」或「复活」
    func testFailedWritesLeaveTheListAlone() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("elink-ssh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageStore(path: directory.appendingPathComponent("usage.db").path)
        let monitor = SSHServerMonitor(store: SSHServerStore(store: store), transport: transport)
        try monitor.save(server("a"))
        XCTAssertTrue(store.saveSSHServersData(Data("broken".utf8)))
        XCTAssertThrowsError(try monitor.save(server("b")))
        XCTAssertThrowsError(try monitor.remove(id: "a"))
        XCTAssertEqual(monitor.servers.map(\.id), ["a"])
        wait("读完") { [transport] in transport.active == 0 && transport.count("a.example") == 1 }
        XCTAssertEqual(transport.count("b.example"), 0)
    }
}
