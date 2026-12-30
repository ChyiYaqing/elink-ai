import Foundation

/// 远端采集脚本和它的输出解析。纯函数，不做网络。
///
/// 脚本只负责把系统自己的原始输出分段搬回来，挑选和换算都在这边做：这样各种系统的
/// 真实输出可以直接当测试素材，不需要连服务器。
enum SSHProbe {
    static let beginMarker = "ELINK-PROBE-BEGIN"
    static let endMarker = "ELINK-PROBE-END"

    /// 整段包在 `{ }` 里：sh 会先读完再执行，传到一半断开时不会只跑半截；
    /// stdin 换成 /dev/null 是因为脚本本身就从 stdin 进来，子命令不能把它读走。
    ///
    /// 「哪些是真实硬件」只有 /sys 知道，所以由脚本列出名字：
    /// - 网卡：有 `device` 才是硬件。上级（`master`）也是硬件的要跳过——Azure 的加速网卡
    ///   和它的合成网卡计的是同一份流量；上级是 bond、网桥这类虚拟设备时照常计入。
    /// - 磁盘：/sys/block 里没有分区；loop、ram、zram、dm、md 都没有 `device`。
    ///   `hidden` 是 NVMe 多路径的底层通道，流量已算在对外的那块盘上。
    static let script = #"""
    {
    LC_ALL=C
    PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
    export LC_ALL PATH
    printf '\n%s\n' ELINK-PROBE-BEGIN
    system=$(uname -s)
    echo @system; echo "$system"
    echo @hostname; uname -n
    case $system in
    Linux)
        echo @os; grep -h '^PRETTY_NAME=' /etc/os-release /usr/lib/os-release
        echo @load; cat /proc/loadavg
        echo @uptime; cat /proc/uptime
        echo @memory; cat /proc/meminfo
        echo @df; df -kP /
        echo @cpu
        cores=0
        while read -r key values; do
            case $key in
            cpu) echo "$values" ;;
            cpu[0-9]*) cores=$((cores + 1)) ;;
            *) break ;;
            esac
        done < /proc/stat
        sleep 1
        read -r key values < /proc/stat && echo "$values"
        echo @cores; echo "$cores"
        echo @nics
        for path in /sys/class/net/*; do
            [ -e "$path/device" ] && [ ! -e "$path/master/device" ] && echo "${path##*/}"
        done
        echo @disks
        for path in /sys/block/*; do
            hidden=0
            [ -r "$path/hidden" ] && read -r hidden < "$path/hidden"
            [ -e "$path/device" ] && [ "$hidden" != 1 ] && echo "${path##*/}"
        done
        echo @net; cat /proc/net/dev
        echo @diskio; cat /proc/diskstats
        ;;
    Darwin)
        echo @os; sw_vers -productVersion
        echo @load; sysctl -n vm.loadavg
        echo @boot; sysctl -n kern.boottime
        echo @now; date +%s
        echo @cores; sysctl -n hw.logicalcpu
        echo @memsize; sysctl -n hw.memsize
        echo @memory; vm_stat
        echo @swap; sysctl -n vm.swapusage
        echo @df; df -kP /System/Volumes/Data || df -kP /
        echo @cpu; top -l 2 -n 0 -s 1 | grep '^CPU usage'
        echo @net; netstat -ibn | grep '<Link#'
        echo @diskio; ioreg -rc IOBlockStorageDevice -d 2 -l -w0 |
            grep -E '^\+-o|"Protocol Characteristics"|"Statistics"'
        ;;
    esac
    printf '\n%s\n' ELINK-PROBE-END
    } </dev/null 2>/dev/null
    """# + "\n"

    /// `previous` 用来算速率和 Linux 的平均 CPU；没有或计数器回退（重启过）时速率为 nil。
    static func parse(_ data: Data, previous: SSHReading?, now: Date) -> Result<SSHReading, SSHFailure> {
        // 正常只有几 KB；网卡和磁盘上千时也到不了 1 MB
        guard data.count <= 1 << 20, let sections = sections(data),
              let name = sections["system"]?.first else { return .failure(.malformed) }

        var reading = SSHReading(system: .linux, hostname: text(sections["hostname"]?.first) ?? "",
                                 os: "", cores: 0, load: load(sections["load"]?.first), fetchedAt: now)
        // 这一项在接口里不是可选的，0 表示没读到
        if let cores = number(sections["cores"]?.first), (1...65536).contains(cores) {
            reading.cores = Int(cores)
        }

        let network: Totals?
        let diskIO: Totals?
        switch name {
        case "Linux":
            reading.os = linuxName(sections["os"]?.first) ?? "Linux"
            reading.uptimeSeconds = seconds(tokens(sections["uptime"]?.first).first)
            let samples = sections["cpu"] ?? []
            reading.cpuTicks = samples.count == 2 ? samples[1] : nil
            let cpu = linuxCPU(samples)
            (reading.cpuPercent, reading.cpuIOWaitPercent) = (cpu?.busy, cpu?.ioWait)
            (reading.memory, reading.swap) = linuxMemory(sections["memory"] ?? [])
            reading.disk = disk(sections["df"] ?? [], sharedContainer: false)
            network = linuxNetwork(sections["net"] ?? [], hardware: sections["nics"] ?? [])
            diskIO = linuxDiskIO(sections["diskio"] ?? [], hardware: sections["disks"] ?? [])
        case "Darwin":
            reading.system = .macOS
            reading.os = text(sections["os"]?.first).map { "macOS \($0)" } ?? "macOS"
            reading.uptimeSeconds = macUptime(boot: sections["boot"]?.first, now: sections["now"]?.first)
            reading.cpuPercent = macCPU(sections["cpu"] ?? [])
            reading.memory = macMemory(sections["memory"] ?? [], total: sections["memsize"]?.first)
            reading.swap = macSwap(sections["swap"]?.first)
            reading.disk = disk(sections["df"] ?? [], sharedContainer: true)
            network = macNetwork(sections["net"] ?? [])
            diskIO = macDiskIO(sections["diskio"] ?? [])
        default:
            return .failure(.unsupportedSystem)
        }
        // 一项都没读到不是「读数为空」，而是这份输出不可信
        guard !reading.load.isEmpty || reading.cpuPercent != nil || reading.memory != nil else {
            return .failure(.malformed)
        }

        let baseline = previous.flatMap { comparable($0, with: reading) ? $0 : nil }
        let elapsed = baseline.map { now.timeIntervalSince($0.fetchedAt) } ?? 0
        reading.network = throughput(network, since: baseline?.network, elapsed: elapsed)
        reading.diskIO = throughput(diskIO, since: baseline?.diskIO, elapsed: elapsed)
        // 1 秒的采样会漏掉两次读数之间的忙和闲
        if let before = baseline?.cpuTicks, let after = reading.cpuTicks,
           let average = linuxCPU([before, after]) {
            (reading.cpuPercent, reading.cpuIOWaitPercent) = (average.busy, average.ioWait)
        }
        return .success(reading)
    }

    // MARK: - 分段

    /// 只认首尾标记之间的内容：登录脚本可能在前后打印任何东西；缺尾标记就是没传完。
    static func sections(_ data: Data) -> [String: [String]]? {
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard let begin = lines.lastIndex(where: { $0 == beginMarker }),
              let end = lines[begin...].firstIndex(where: { $0 == endMarker }) else { return nil }
        var result: [String: [String]] = [:]
        var current: String?
        for line in lines[(begin + 1)..<end] {
            if line.first == "@" {
                current = String(line.dropFirst())
            } else if let current {
                result[current, default: []].append(String(line))
            }
        }
        return result
    }

    // MARK: - Linux

    static func linuxName(_ line: String?) -> String? {
        guard let value = line?.split(separator: "=", maxSplits: 1).dropFirst().first else { return nil }
        return text(value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")))
    }

    /// 两次 /proc/stat 的差。iowait 不算占用，单独给出；steal 算占用，因为这段时间本机确实用不上；
    /// guest 已经包含在 user 里，不再加。
    static func linuxCPU(_ samples: [String]) -> (busy: Double, ioWait: Double?)? {
        guard samples.count == 2 else { return nil }
        let parsed = samples.map { tokens($0).prefix(8).map { number($0) } }
        guard parsed[0].count >= 4, parsed[0].count == parsed[1].count else { return nil }
        var total = 0.0
        var idle = 0.0
        var ioWait = 0.0
        for (index, pair) in zip(parsed[0], parsed[1]).enumerated() {
            guard let before = pair.0, let after = pair.1 else { return nil }
            // 内核的 iowait 偶尔会倒退，单项按没有变化处理
            let delta = max(0, Double(after) - Double(before))
            total += delta
            if index == 3 { idle += delta }
            if index == 4 { ioWait += delta }
        }
        guard total > 0 else { return nil }
        // 很老的内核没有 iowait 这一列
        return ((total - idle - ioWait) / total * 100, parsed[0].count > 4 ? ioWait / total * 100 : nil)
    }

    static func linuxMemory(_ lines: [String]) -> (memory: VpsUsagePair?, swap: VpsUsagePair?) {
        var values: [String: Int64] = [:]
        for line in lines {
            let fields = tokens(line)
            guard fields.count >= 2, fields[0].last == ":" else { continue }
            values[String(fields[0].dropLast())] = bytes(fields[1], unit: 1024)
        }
        func used(_ total: String, available: Int64?) -> VpsUsagePair? {
            guard let total = values[total], let available else { return nil }
            return VpsUsagePair(used: max(0, total - available), total: total)
        }
        // 3.14 之前的内核没有 MemAvailable，按 `free` 的老办法估算；tmpfs 占的页算在
        // Cached 里但不能回收，要扣掉
        let estimated = values["MemFree"].map { free in
            max(0, ["Buffers", "Cached", "SReclaimable"].reduce(free) { $0 + min(values[$1] ?? 0, maxCounter / 4) }
                - (values["Shmem"] ?? 0))
        }
        return (used("MemTotal", available: values["MemAvailable"] ?? estimated),
                used("SwapTotal", available: values["SwapFree"]))
    }

    /// 有硬件网卡时只算它们：网桥、隧道、容器的流量最终都从硬件网卡进出。
    /// 容器里没有硬件网卡，退回到按名字排除虚拟接口。
    static func linuxNetwork(_ lines: [String], hardware: [String]) -> Totals? {
        var interfaces: [(name: String, incoming: Int64?, outgoing: Int64?)] = []
        for line in lines {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let fields = tokens(parts[1])
            guard fields.count >= 9 else { continue }
            interfaces.append((parts[0].trimmingCharacters(in: .whitespaces),
                               bytes(fields[0], unit: 1), bytes(fields[8], unit: 1)))
        }
        let hardware = Set(hardware)
        let physical = interfaces.filter { hardware.contains($0.name) }
        let counted = physical.isEmpty
            ? interfaces.filter { item in !virtualInterfaces.contains { item.name.hasPrefix($0) } }
            : physical
        return sum(counted.map { ($0.incoming, $0.outgoing) })
    }

    private static let virtualInterfaces = [
        "lo", "docker", "podman", "veth", "br", "virbr", "vmbr", "lxcbr", "lxdbr", "vnet", "tap", "tun",
        "wg", "nebula", "tailscale", "zt", "ppp", "bond", "team", "dummy", "ifb", "cni", "flannel", "cali",
        "cilium", "kube", "nodelocaldns", "vxlan", "geneve", "gre", "erspan", "sit", "ip6", "ip_vti", "macvtap",
    ]

    /// 扇区固定按 512 字节计，与磁盘的真实扇区大小无关。
    static func linuxDiskIO(_ lines: [String], hardware: [String]) -> Totals? {
        let hardware = Set(hardware)
        return sum(lines.compactMap { line in
            let fields = tokens(line)
            guard fields.count >= 10, hardware.contains(String(fields[2])) else { return nil }
            return (bytes(fields[5], unit: 512), bytes(fields[9], unit: 512))
        })
    }

    // MARK: - macOS

    static func macUptime(boot: String?, now: String?) -> Double? {
        // { sec = 1797305898, usec = 356018 } Tue Dec 15 …
        let fields = tokens(boot)
        guard fields.count >= 4, fields[1] == "sec",
              let boot = number(fields[3].prefix { $0 != "," }), let now = number(now) else { return nil }
        return seconds("\(Double(now) - Double(boot))")
    }

    /// `top` 的第一次采样是开机以来的平均，只有第二次才是现在。
    static func macCPU(_ lines: [String]) -> Double? {
        guard lines.count == 2 else { return nil }
        let fields = tokens(lines[1])
        guard let index = fields.firstIndex(of: "idle"), index > 0, fields[index - 1].last == "%",
              let idle = Double(fields[index - 1].dropLast()), (0...100).contains(idle) else { return nil }
        return 100 - idle
    }

    /// 活动监视器的「已使用」：App（匿名页减去可清除的）+ 联动 + 被压缩。
    static func macMemory(_ lines: [String], total: String?) -> VpsUsagePair? {
        // Mach Virtual Memory Statistics: (page size of 16384 bytes)
        let header = tokens(lines.first)
        guard let index = header.firstIndex(of: "of"), index + 1 < header.count,
              let page = number(header[index + 1]), (1...(1 << 20)).contains(page),
              let total = bytes(total, unit: 1) else { return nil }
        func size(_ key: String) -> Int64? {
            lines.first { $0.hasPrefix(key + ":") }
                .flatMap { bytes(tokens($0).last.map { $0.prefix { $0 != "." } }, unit: page) }
        }
        guard let anonymous = size("Anonymous pages"), let purgeable = size("Pages purgeable"),
              let wired = size("Pages wired down"),
              let compressed = size("Pages occupied by compressor") else { return nil }
        return VpsUsagePair(used: max(0, anonymous - purgeable) + wired + compressed, total: total)
    }

    static func macSwap(_ line: String?) -> VpsUsagePair? {
        // total = 2048.00M  used = 607.06M  free = 1440.94M  (encrypted)
        let fields = tokens(line)
        func size(_ key: Substring) -> Int64? {
            guard let index = fields.firstIndex(of: key), index + 2 < fields.count,
                  fields[index + 2].last == "M",
                  let value = Double(fields[index + 2].dropLast()), (0...1e9).contains(value) else { return nil }
            return Int64(value * 1_048_576)
        }
        guard let total = size("total"), let used = size("used") else { return nil }
        return VpsUsagePair(used: used, total: total)
    }

    /// 实体网卡（有线、Wi-Fi）都叫 en*；utun、awdl、bridge、vmenet 等都是虚拟的。
    static func macNetwork(_ lines: [String]) -> Totals? {
        sum(lines.compactMap { line in
            let fields = tokens(line)
            // 有些行没有 MAC 地址那一列，所以从右边数
            guard fields.count >= 10, fields[2].hasPrefix("<Link#"),
                  fields[0].range(of: #"^en[0-9]+\*?$"#, options: .regularExpression) != nil else { return nil }
            return (bytes(fields[fields.count - 5], unit: 1), bytes(fields[fields.count - 2], unit: 1))
        })
    }

    /// 磁盘映像的读写最终落在实体盘上，再算一次就重复了。
    static func macDiskIO(_ lines: [String]) -> Totals? {
        var isImage = false
        var disks: [(Int64?, Int64?)] = []
        for line in lines {
            if line.hasPrefix("+-o") {
                isImage = false
            } else if line.contains("\"Protocol Characteristics\"") {
                isImage = line.contains("\"Physical Interconnect Location\"=\"File\"")
            } else if !isImage, let read = field("\"Bytes (Read)\"=", in: line),
                      let written = field("\"Bytes (Write)\"=", in: line) {
                disks.append((bytes(read, unit: 1), bytes(written, unit: 1)))
            }
        }
        return sum(disks)
    }

    private static func field(_ key: String, in line: String) -> Substring? {
        line.range(of: key).map { line[$0.upperBound...].prefix { $0.isASCII && $0.isNumber } }
    }

    // MARK: - 共用

    /// `sharedContainer`：APFS 的各个卷共用一份空间，「已用」列只是数据卷自己的，
    /// 用它会显得剩余很多；总量减可用才对得上还能写多少。
    static func disk(_ lines: [String], sharedContainer: Bool) -> VpsUsagePair? {
        let fields = tokens(lines.last)
        // 文件系统名可能带空格，从 `86%` 那一列往回数
        guard let index = fields.firstIndex(where: { $0.last == "%" && Int($0.dropLast()) != nil }), index >= 4,
              let total = bytes(fields[index - 3], unit: 1024), let used = bytes(fields[index - 2], unit: 1024),
              let available = bytes(fields[index - 1], unit: 1024) else { return nil }
        return VpsUsagePair(used: sharedContainer ? max(0, total - available) : used, total: total)
    }

    typealias Totals = (incoming: Int64, outgoing: Int64)

    /// 累计字节的上限。每一项和每一步的和都不超过它，加法就不会溢出。
    /// 比 `KiwiVMMonitor.maxPlausibleBytes` 大：开机几年的机器，累计读写可以超过 1 PB。
    static let maxCounter: Int64 = 1 << 60

    /// 有一项看不懂就整个不要：少算一块网卡的总数是错的，而且下次会变成假的速率。
    static func sum(_ items: [(Int64?, Int64?)]) -> Totals? {
        guard !items.isEmpty else { return nil }
        var total: Totals = (0, 0)
        for (incoming, outgoing) in items {
            guard let incoming, let outgoing else { return nil }
            total = (total.incoming + incoming, total.outgoing + outgoing)
            guard total.incoming <= maxCounter, total.outgoing <= maxCounter else { return nil }
        }
        return total
    }

    /// 运行时间变短说明重启过：计数器从零重来，只是碰巧可能又超过了上次的值。
    static func comparable(_ previous: SSHReading, with current: SSHReading) -> Bool {
        guard previous.system == current.system else { return false }
        guard let before = previous.uptimeSeconds, let after = current.uptimeSeconds else { return true }
        return after >= before
    }

    static func throughput(_ totals: Totals?, since previous: SSHThroughput?, elapsed: Double) -> SSHThroughput? {
        guard let totals else { return nil }
        var result = SSHThroughput(incomingTotal: totals.incoming, outgoingTotal: totals.outgoing)
        if let previous, elapsed > 0, totals.incoming >= previous.incomingTotal,
           totals.outgoing >= previous.outgoingTotal {
            result.incomingPerSecond = Double(totals.incoming - previous.incomingTotal) / elapsed
            result.outgoingPerSecond = Double(totals.outgoing - previous.outgoingTotal) / elapsed
        }
        return result
    }

    static func load(_ line: String?) -> [Double] {
        let values = tokens(line).filter { $0 != "{" }.prefix(3).compactMap { Double($0) }
        return values.count == 3 && values.allSatisfy { (0...1e6).contains($0) } ? values : []
    }

    static func seconds<S: StringProtocol>(_ value: S?) -> Double? {
        guard let value, let number = Double(value), (0...1e10).contains(number) else { return nil }
        return number
    }

    static func number<S: StringProtocol>(_ value: S?) -> Int64? {
        guard let value, let number = Int64(value), (0...maxCounter).contains(number) else { return nil }
        return number
    }

    /// 先除后比，乘法不会溢出。
    static func bytes<S: StringProtocol>(_ value: S?, unit: Int64) -> Int64? {
        guard let value = number(value), value <= maxCounter / unit else { return nil }
        return value * unit
    }

    static func tokens<S: StringProtocol>(_ line: S?) -> [S.SubSequence] {
        line?.split(whereSeparator: { $0 == " " || $0 == "\t" }) ?? []
    }

    /// 按 Unicode 标量截断：一个「字符」可以叠任意多个组合符号，按字符数限制不住长度。
    static func text<S: StringProtocol>(_ value: S?) -> String? {
        guard let value else { return nil }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: value.unicodeScalars.lazy
            .filter { !CharacterSet.controlCharacters.contains($0) }.prefix(128))
        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }
}
