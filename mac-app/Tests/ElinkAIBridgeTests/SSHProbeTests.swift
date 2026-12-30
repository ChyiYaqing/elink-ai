import XCTest
@testable import ElinkAIBridge

/// 采集脚本的输出解析。素材是真实机器的输出，已删减并去掉主机名、地址和序列号。
final class SSHProbeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_798_542_000)

    private func parse(_ text: String, previous: SSHReading? = nil, after seconds: TimeInterval = 0)
        -> Result<SSHReading, SSHFailure> {
        SSHProbe.parse(Data(text.utf8), previous: previous, now: now.addingTimeInterval(seconds))
    }

    private func reading(_ text: String, previous: SSHReading? = nil, after seconds: TimeInterval = 0) throws
        -> SSHReading {
        try parse(text, previous: previous, after: seconds).get()
    }

    // MARK: - 主回归：每个数字都与当时用独立命令读到的一致

    func testUbuntuContainer() throws {
        let value = try reading(Self.ubuntu)
        XCTAssertEqual(value.system, .linux)
        XCTAssertEqual(value.hostname, "web-1")
        XCTAssertEqual(value.os, "Ubuntu 26.04.1 LTS")
        XCTAssertEqual(value.cores, 10)
        XCTAssertEqual(value.uptimeSeconds, 9032.61)
        XCTAssertEqual(value.load, [0.30, 0.07, 0.02])
        // 十个核里跑满三个
        XCTAssertEqual(try XCTUnwrap(value.cpuPercent), 30.19, accuracy: 0.01)
        XCTAssertEqual(value.memory, VpsUsagePair(used: (8_124_452 - 7_494_100) * 1024, total: 8_124_452 * 1024))
        XCTAssertEqual(value.swap, VpsUsagePair(used: 0, total: 1_048_572 * 1024))
        XCTAssertEqual(value.disk, VpsUsagePair(used: 7_931_140 * 1024, total: 1_055_761_844 * 1024))
        // 容器里没有硬件网卡，按名字排除隧道后只剩 eth0
        XCTAssertEqual(value.network, SSHThroughput(incomingTotal: 1172, outgoingTotal: 126))
        // vda + vdb，不含分区 vda1
        XCTAssertEqual(value.diskIO, SSHThroughput(incomingTotal: 1_303_688_192, outgoingTotal: 1_803_616_256))
        XCTAssertEqual(value.fetchedAt, now)
    }

    func testMac() throws {
        let value = try reading(Self.mac)
        XCTAssertEqual(value.system, .macOS)
        XCTAssertEqual(value.hostname, "mini.local")
        XCTAssertEqual(value.os, "macOS 27.3")
        XCTAssertEqual(value.cores, 10)
        XCTAssertEqual(value.uptimeSeconds, 1_236_168)
        XCTAssertEqual(value.load, [3.32, 3.36, 2.80])
        // 第二次采样，不是第一次的 25.47
        XCTAssertEqual(try XCTUnwrap(value.cpuPercent), 10.85, accuracy: 0.001)
        XCTAssertNil(value.cpuIOWaitPercent, "macOS 没有这一项")
        XCTAssertEqual(value.memory, VpsUsagePair(used: (211_914 - 6881 + 121_952 + 318_061) * 16384,
                                                  total: 17_179_869_184))
        XCTAssertEqual(value.swap, VpsUsagePair(used: 636_548_546, total: 2_147_483_648))
        // 总量减可用：同一容器里系统卷占的空间也要算
        XCTAssertEqual(value.disk, VpsUsagePair(used: (239_362_496 - 30_314_888) * 1024, total: 239_362_496 * 1024))
        XCTAssertEqual(value.network, SSHThroughput(incomingTotal: 138_110_551_995, outgoingTotal: 137_804_503_359))
        // 不含磁盘映像读的 17,865,522,176 字节
        XCTAssertEqual(value.diskIO, SSHThroughput(incomingTotal: 1_375_491_989_504, outgoingTotal: 1_365_000_000_000))
    }

    /// 有容器的宿主机：同一份流量同时出现在 eth0、网桥和 veth 上，只能算 eth0。
    func testHardwareInterfacesWinOverBridgesAndTunnels() {
        let lines = """
        Inter-|   Receive                                                |  Transmit
         face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
            lo:     896      12    0    0    0     0          0         0      896      12    0    0    0     0       0          0
          eth0: 173175232   72180    0    0    0     0          0         0  3373638   47154    0    0    0     0       0          0
        services1:    8984     101    0    0    0     0          0         0     7936      91    0    0    0     0       0          0
        br-87ceec857873:     168       6    0    0    0     0          0         0      880       8    0    1    0     0       0          0
        docker0: 1036304   18259    0    0    0     0          0         0 67721864   30286    0    2    0     0       0          0
        """.components(separatedBy: "\n")
        let physical = SSHProbe.linuxNetwork(lines, hardware: ["eth0"])
        XCTAssertEqual(physical?.incoming, 173_175_232)
        XCTAssertEqual(physical?.outgoing, 3_373_638)
        // /sys 是宿主机的、名字对不上时，也要退回按名字判断
        XCTAssertEqual(SSHProbe.linuxNetwork(lines, hardware: ["ens3"])?.incoming, 173_175_232 + 8984)
        XCTAssertNil(SSHProbe.linuxNetwork([lines[2]], hardware: []), "只有 lo 时没有读数，不是 0")
    }

    // MARK: - 换算里的取舍

    func testCPUReportsIowaitSeparatelyAndCountsStealAsBusy() throws {
        // user 10（其中 guest 5）、idle 60、iowait 20、steal 10
        let value = SSHProbe.linuxCPU(["100 0 0 100 100 0 0 0 50 0", "110 0 0 160 120 0 0 10 55 0"])
        XCTAssertEqual(try XCTUnwrap(value).busy, 20, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(value?.ioWait), 20, accuracy: 0.001)
        XCTAssertNil(SSHProbe.linuxCPU(["1 2 3 4", "1 2 3 4"]), "两次相同时没有读数")
        XCTAssertNil(SSHProbe.linuxCPU(["1 2 3 4"]))
        XCTAssertNil(try XCTUnwrap(SSHProbe.linuxCPU(["0 0 0 0", "50 0 0 50"])).ioWait, "没有这一列时不是 0")
        // iowait 倒退
        XCTAssertEqual(try XCTUnwrap(SSHProbe.linuxCPU(["0 0 0 0 50", "50 0 0 50 40"])).busy, 50, accuracy: 0.001)
    }

    func testMemoryWithoutMemAvailable() {
        let lines = ["MemTotal: 1000 kB", "MemFree: 100 kB", "Buffers: 50 kB", "Cached: 300 kB",
                     "SReclaimable: 30 kB", "Shmem: 80 kB", "SwapTotal: 0 kB", "SwapFree: 0 kB"]
        let value = SSHProbe.linuxMemory(lines)
        XCTAssertEqual(value.memory, VpsUsagePair(used: 600 * 1024, total: 1000 * 1024))
        XCTAssertNil(value.swap, "没有交换分区")
    }

    func testIntelMacUsesItsOwnPageSize() {
        let lines = ["Mach Virtual Memory Statistics: (page size of 4096 bytes)", "Anonymous pages: 100.",
                     "Pages purgeable: 10.", "Pages wired down: 20.", "Pages occupied by compressor: 5."]
        XCTAssertEqual(SSHProbe.macMemory(lines, total: "1048576"), VpsUsagePair(used: 115 * 4096, total: 1_048_576))
    }

    /// 读不到的项是 nil，其余照常。
    func testMissingSectionsStayNil() throws {
        let value = try reading("""
        ELINK-PROBE-BEGIN
        @system
        Linux
        @hostname
        a
        @load
        0.1 0.2 0.3 1/2 3
        @cores
        0
        ELINK-PROBE-END
        """)
        XCTAssertEqual(value.load, [0.1, 0.2, 0.3])
        XCTAssertEqual(value.os, "Linux")
        XCTAssertNil(value.uptimeSeconds)
        XCTAssertNil(value.cpuPercent)
        XCTAssertNil(value.memory)
        XCTAssertNil(value.swap)
        XCTAssertNil(value.disk)
        XCTAssertNil(value.network)
        XCTAssertNil(value.diskIO)
    }

    // MARK: - 速率

    func testRatesNeedTwoReadings() throws {
        let first = try reading(Self.ubuntu)
        XCTAssertNil(first.network?.incomingPerSecond)
        let later = Self.ubuntu.replacingOccurrences(of: "eth0:    1172", with: "eth0:    6172")
            .replacingOccurrences(of: " 3522688 ", with: " 3522788 ")
        let second = try reading(later, previous: first, after: 10)
        XCTAssertEqual(second.network?.incomingPerSecond, 500)
        XCTAssertEqual(second.network?.outgoingPerSecond, 0)
        XCTAssertEqual(second.diskIO?.incomingPerSecond, 0)
        XCTAssertEqual(second.diskIO?.outgoingPerSecond, 5120)
    }

    /// CPU 算两次读数之间的平均；算不出来时退回 1 秒的采样。
    func testCPUAveragesSinceThePreviousReading() throws {
        let first = try reading(Self.ubuntu)
        // 两次读数之间共 5000：忙 3000。最后 1 秒的采样全是空闲
        let later = Self.ubuntu
            .replacingOccurrences(of: "77150 0 4210 8947646", with: "80452 0 4211 8949349")
            .replacingOccurrences(of: "77452 0 4211 8948349", with: "80452 0 4211 8950349")
        XCTAssertEqual(try XCTUnwrap(try reading(later, previous: first, after: 5).cpuPercent), 60, accuracy: 0.1)
        XCTAssertLessThan(try XCTUnwrap(try reading(later).cpuPercent), 1, "第一次读数只有 1 秒的采样")
        let rebooted = later.replacingOccurrences(of: "9032.61", with: "30.00")
        XCTAssertLessThan(try XCTUnwrap(try reading(rebooted, previous: first, after: 5).cpuPercent), 1)
        XCTAssertEqual(try XCTUnwrap(try reading(Self.ubuntu, previous: first, after: 5).cpuPercent), 30.19,
                       accuracy: 0.01, "累计值没有变化")
    }

    /// 等磁盘的时间和 CPU 一样，算两次读数之间的平均，不用最后 1 秒的。
    func testIOWaitAveragesSinceThePreviousReading() throws {
        func text(_ before: String, _ after: String) -> String {
            """
            ELINK-PROBE-BEGIN
            @system
            Linux
            @hostname
            a
            @uptime
            100.00 0
            @load
            6.95 4.32 1.79 1/2 3
            @cpu
            \(before)
            \(after)
            @cores
            4
            ELINK-PROBE-END
            """
        }
        let first = try reading(text("0 0 0 0 0", "10 0 0 90 0"))
        XCTAssertEqual(first.cpuIOWaitPercent, 0)
        let second = try reading(text("210 0 0 540 350", "210 0 0 640 350"), previous: first, after: 5)
        XCTAssertEqual(try XCTUnwrap(second.cpuPercent), 18.18, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(second.cpuIOWaitPercent), 31.82, accuracy: 0.01)
    }

    func testNoRatesAfterCounterResetRebootOrClockChange() throws {
        let first = try reading(Self.ubuntu)
        let reset = Self.ubuntu.replacingOccurrences(of: "eth0:    1172", with: "eth0:      10")
        XCTAssertNil(try reading(reset, previous: first, after: 10).network?.incomingPerSecond)
        XCTAssertNil(try reading(reset, previous: first, after: 10).network?.outgoingPerSecond)
        // 重启后计数器碰巧更大
        let rebooted = Self.ubuntu.replacingOccurrences(of: "9032.61", with: "30.00")
        XCTAssertNil(try reading(rebooted, previous: first, after: 10).diskIO?.incomingPerSecond)
        XCTAssertNil(try reading(Self.ubuntu, previous: first, after: 0).network?.incomingPerSecond)
        XCTAssertNil(try reading(Self.ubuntu, previous: first, after: -5).network?.incomingPerSecond)
    }

    // MARK: - 不可信的输出

    func testShellNoiseAroundTheMarkersIsIgnored() throws {
        let noisy = "Welcome!\n@load\n9 9 9\n" + Self.ubuntu + "\nlogout\n@load\n8 8 8\n"
        XCTAssertEqual(try reading(noisy), try reading(Self.ubuntu))
        XCTAssertEqual(try reading(Self.ubuntu.replacingOccurrences(of: "\n", with: "\r\n")).load, [0.30, 0.07, 0.02])
    }

    func testTruncatedOrForeignOutputIsMalformed() {
        let truncated = Self.ubuntu.replacingOccurrences(of: SSHProbe.endMarker, with: "")
        for text in ["", "Permission denied", truncated, "ELINK-PROBE-END\nELINK-PROBE-BEGIN",
                     "ELINK-PROBE-BEGIN\nELINK-PROBE-END", "ELINK-PROBE-BEGIN\n@system\nLinux\nELINK-PROBE-END"] {
            XCTAssertEqual(parse(text), .failure(.malformed), text)
        }
        XCTAssertEqual(parse(Self.ubuntu + String(repeating: "x", count: 1 << 20)), .failure(.malformed))
    }

    func testOtherSystemsAreUnsupported() {
        XCTAssertEqual(parse("\nELINK-PROBE-BEGIN\n@system\nFreeBSD\n@hostname\nbsd\n\nELINK-PROBE-END\n"),
                       .failure(.unsupportedSystem))
    }

    func testAbsurdNumbersAreDropped() throws {
        let max = String(Int64.max)
        var text = Self.ubuntu.replacingOccurrences(of: "7494100", with: max)
        text = text.replacingOccurrences(of: "eth0:    1172", with: "eth0: \(max)")
        text = text.replacingOccurrences(of: " 3522688 ", with: " \(max) ")
        text = text.replacingOccurrences(of: "9032.61", with: "nan")
        text = text.replacingOccurrences(of: "7931140 ", with: "-1 ")
        let value = try reading(text)
        XCTAssertNil(value.network)
        XCTAssertNil(value.diskIO)
        XCTAssertNil(value.uptimeSeconds)
        XCTAssertNil(value.disk)
    }

    func testStringsAreCleanedAndBounded() throws {
        let long = String(repeating: "e\u{301}", count: 500)
        let value = try reading(Self.ubuntu.replacingOccurrences(of: "web-1", with: "\u{1b}[31m\u{202e}\u{7}" + long))
        XCTAssertTrue(value.hostname.hasPrefix("[31m"))
        XCTAssertLessThanOrEqual(value.hostname.unicodeScalars.count, 128)
    }

    /// 固定种子的随机破坏：任何输入都不能崩，能解析出来的值必须在范围内。
    func testRandomDamageNeverCrashesOrEscapesBounds() throws {
        var random = SplitMix(state: 20_261_229)
        let junk = ["9223372036854775807", "-9223372036854775808", "99999999999999999999999", "1e308", "nan", "-inf",
                    "", "\0", "\n", "@", "%", "= ", "\u{202e}", "0x1p1023", "@system\nDarwin\n", "@system\nLinux\n",
                    SSHProbe.beginMarker + "\n", "\n" + SSHProbe.endMarker + "\n"].map { Array($0.utf8) }
        var parsed = 0
        for round in 0..<3000 {
            let source = round % 2 == 0 ? Self.ubuntu : Self.mac
            let previous = try reading(source)
            var bytes = Array(source.utf8)
            for _ in 0..<Int.random(in: 1...12, using: &random) {
                let start = Int.random(in: 0..<bytes.count, using: &random)
                let end = min(bytes.count, start + Int.random(in: 0...12, using: &random))
                switch Int.random(in: 0..<3, using: &random) {
                case 0: bytes[start] = UInt8.random(in: 0...255, using: &random)
                case 1: bytes.replaceSubrange(start..<end, with: junk.randomElement(using: &random)!)
                default: bytes[start] = UInt8.random(in: 48...57, using: &random)
                }
            }
            guard case let .success(value) = SSHProbe.parse(Data(bytes), previous: previous,
                                                            now: now.addingTimeInterval(10)) else { continue }
            parsed += 1
            if let cpu = value.cpuPercent { XCTAssertTrue((0...100).contains(cpu)) }
            for pair in [value.memory, value.swap, value.disk].compactMap({ $0 }) {
                XCTAssertTrue(pair.usedBytes >= 0 && pair.usedBytes <= pair.totalBytes)
            }
            for item in [value.network, value.diskIO].compactMap({ $0 }) {
                XCTAssertTrue(item.incomingTotal >= 0 && item.outgoingTotal >= 0)
                for rate in [item.incomingPerSecond, item.outgoingPerSecond].compactMap({ $0 }) {
                    XCTAssertTrue(rate.isFinite && rate >= 0)
                }
            }
            XCTAssertTrue(value.load.allSatisfy { $0.isFinite && $0 >= 0 })
            for text in [value.hostname, value.os] {
                XCTAssertLessThanOrEqual(text.unicodeScalars.count, 140)
                XCTAssertNil(text.rangeOfCharacter(from: .controlCharacters))
            }
        }
        XCTAssertGreaterThan(parsed, 500, "破坏得太狠，等于没测到数值解析")
    }

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    // MARK: - 脚本本身

    /// 在跑测试的这台 Mac 上真的执行一次（约 1.5 秒）。
    func testScriptRunsOnThisMac() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(Data(SSHProbe.script.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let value = try SSHProbe.parse(data, previous: nil, now: Date()).get()
        XCTAssertEqual(value.system, .macOS)
        XCTAssertEqual(value.cores, ProcessInfo.processInfo.activeProcessorCount)
        XCTAssertEqual(value.memory?.totalBytes, Int64(ProcessInfo.processInfo.physicalMemory))
        XCTAssertEqual(value.load.count, 3)
        XCTAssertNotNil(value.uptimeSeconds)
        XCTAssertNotNil(value.cpuPercent)
        XCTAssertNotNil(value.disk)
    }

    // MARK: - 素材

    static let ubuntu = """

    ELINK-PROBE-BEGIN
    @system
    Linux
    @hostname
    web-1
    @os
    PRETTY_NAME="Ubuntu 26.04.1 LTS"
    PRETTY_NAME="Ubuntu 26.04.1 LTS"
    @load
    0.30 0.07 0.02 5/307 55
    @uptime
    9032.61 89476.45
    @memory
    MemTotal:        8124452 kB
    MemFree:         5802212 kB
    MemAvailable:    7494100 kB
    Buffers:           62476 kB
    Cached:          1752040 kB
    SwapCached:            0 kB
    SwapTotal:       1048572 kB
    SwapFree:        1048572 kB
    Shmem:               640 kB
    SReclaimable:      49856 kB
    HugePages_Total:       0
    @df
    Filesystem     1024-blocks    Used Available Capacity Mounted on
    overlay         1055761844 7931140 994127280       1% /
    @cpu
    77150 0 4210 8947646 491 0 1428 0 0 0
    77452 0 4211 8948349 491 0 1429 0 0 0
    @cores
    10
    @nics
    @disks
    vda
    vdb
    @net
    Inter-|   Receive                                                |  Transmit
     face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
        lo:       0       0    0    0    0     0          0         0        0       0    0    0    0     0       0          0
     tunl0:       0       0    0    0    0     0          0         0        0       0    0    0    0     0       0          0
    ip6tnl0:       0       0    0    0    0     0          0         0        0       0    0    0    0     0       0          0
      eth0:    1172      12    0    0    0     0          0         0      126       3    0    0    0     0       0          0
    @diskio
       1       0 ram0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
       7       0 loop0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
     254       0 vda 5604 2685 2001170 12945 8926 51450 3522688 66076 0 4622 82209 17102 0 2149397656 2412 1753 775
     254       1 vda1 5533 2685 1998810 12939 8926 51450 3522688 66076 0 5367 81428 17102 0 2149397656 2412 0 0
     254      16 vdb 585 0 545096 103 0 0 0 0 0 60 103 0 0 0 0 0 0

    ELINK-PROBE-END

    """

    static let mac = """

    ELINK-PROBE-BEGIN
    @system
    Darwin
    @hostname
    mini.local
    @os
    27.3
    @load
    { 3.32 3.36 2.80 }
    @boot
    { sec = 1797305898, usec = 356018 } Tue Dec 15 11:38:18 2026
    @now
    1798542066
    @cores
    10
    @memsize
    17179869184
    @memory
    Mach Virtual Memory Statistics: (page size of 16384 bytes)
    Pages free:                                    10398.
    Pages active:                                 280889.
    Pages inactive:                               282721.
    Pages wired down:                             121952.
    Pages purgeable:                                6881.
    "Translation faults":                     4693230178.
    File-backed pages:                            352780.
    Anonymous pages:                              211914.
    Pages stored in compressor:                   690770.
    Pages occupied by compressor:                 318061.
    @swap
    total = 2048.00M  used = 607.06M  free = 1440.94M  (encrypted)
    @df
    Filesystem   1024-blocks      Used Available Capacity  Mounted on
    /dev/disk3s5   239362496 182240004  30314888    86%    /System/Volumes/Data
    @cpu
    CPU usage: 6.94% user, 18.51% sys, 74.53% idle
    CPU usage: 5.64% user, 5.20% sys, 89.15% idle
    @net
    lo0        16384 <Link#1>                      45107971     0 25804953780 45107971     0 25804953780     0
    gif0*      1280  <Link#2>                             0     0          0        0     0          0     0
    en0        1500  <Link#7>    02:00:00:00:00:01 179455363     0 138110551995 206767498     0 137804503359     0
    en5        1500  <Link#8>    02:00:00:00:00:02        0     0          0        0     0          0     0
    bridge0    1500  <Link#16>   02:00:00:00:00:03        0     0          0        0     0          0     0
    awdl0*     1500  <Link#17>   02:00:00:00:00:04        0     0          0        0     0          0     0
    utun0      1300  <Link#19>                      6279322     0  880647744  3371956     0 1124918840     0
    @diskio
    +-o NS_01@1  <class IOEmbeddedNVMeBlockDevice, id 0x10000080c, registered, matched, active, busy 0 (162 ms), retain 7>
      |   "Protocol Characteristics" = {"Physical Interconnect"="Apple Fabric","Physical Interconnect Location"="Internal"}
            "Statistics" = {"Operations (Write)"=60087513,"Bytes (Read)"=1375491989504,"Errors (Write)"=0,"Bytes (Write)"=1365000000000,"Operations (Read)"=51811261}
    +-o AppleDiskImageDevice@0  <class AppleDiskImageDevice, id 0x100001509, registered, matched, active, busy 0 (8 ms), retain 10>
      |   "Protocol Characteristics" = {"Physical Interconnect"="Virtual Interface","Physical Interconnect Location"="File"}
            "Statistics" = {"Operations (Write)"=0,"Bytes (Read)"=17865522176,"Errors (Write)"=0,"Bytes (Write)"=0,"Operations (Read)"=814587}

    ELINK-PROBE-END

    """
}
