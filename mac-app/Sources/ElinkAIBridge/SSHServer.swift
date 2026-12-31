import Foundation

/// 用户自己添加、通过 SSH 读取状态的一台服务器。
struct SSHServer: Codable, Equatable, Identifiable {
    enum Auth: String, Codable, CaseIterable {
        /// 与在终端里直接 `ssh` 一样：~/.ssh/config、ssh-agent 和默认私钥
        case automatic
        case password
        case key
    }

    var id: String = UUID().uuidString
    var name: String
    var host: String
    var port: Int = 22
    var user: String
    var auth: Auth = .automatic
    /// 仅 `auth == .password` 时使用
    var password: String = ""
    /// 仅 `auth == .key` 时使用：私钥文件的绝对路径。只记路径，不复制私钥内容。
    var keyPath: String = ""
    /// 私钥的口令，没有就留空
    var passphrase: String = ""
    /// 核实过的主机公钥，每行「类型 公钥」，随账户同步。只在用密码登录时使用：
    /// nil 表示在这台 Mac 上添加的，第一次连接时记下；空字符串表示同步来的，还没有可以比对的公钥，不发密码。
    var hostKeys: String?

    var address: String { port == 22 ? "\(user)@\(host)" : "\(user)@\(host):\(port)" }

    /// 同一地址和用户存了几条时，用登录方式区分；只有一条时是 nil。
    func loginLabel(among servers: [SSHServer]) -> String? {
        guard servers.contains(where: { $0.id != id && ($0.host, $0.port, $0.user) == (host, port, user) }) else { return nil }
        return SSHServerEditor.title(auth)
    }
}

/// 读取失败的原因。每一种都要能分开告诉用户该去改哪里。
enum SSHFailure: Error, Equatable {
    /// 表单内容不合法，附带要显示给用户的话
    case invalid(String)
    /// 密码不对或私钥不被接受
    case authentication
    /// 私钥文件不存在、读不了或格式不对
    case keyUnreadable
    /// 私钥有口令，但没填或填错
    case passphrase
    /// 服务器的主机密钥与上次记下的不同
    case hostKeyChanged
    /// 从其他设备同步来的服务器，还没有核实过主机密钥，不能把密码发出去
    case hostKeyUnverified
    /// 主机名解析不了、端口不通、连接被拒绝
    case unreachable
    case timedOut
    /// 连上了，但不是 Linux 或 macOS
    case unsupportedSystem
    /// 连上了，但返回内容看不懂
    case malformed
}

/// 一次读数。读不到的项是 nil，不用 0 冒充。
struct SSHReading: Equatable {
    enum System: String { case linux, macOS }

    var system: System
    var hostname: String
    /// 发行版或系统版本，如 "Ubuntu 26.04.1 LTS"
    var os: String
    var cores: Int
    var uptimeSeconds: Double?
    /// 1、5、15 分钟平均负载
    var load: [Double]
    /// 0...100。Linux 是上一次读数到现在的平均；第一次读数和 macOS 只有约 1 秒的采样
    var cpuPercent: Double?
    /// CPU 闲着等磁盘的时间占比，不含在 `cpuPercent` 里。负载高而 CPU 不忙多半是因为它。macOS 没有这一项
    var cpuIOWaitPercent: Double?
    /// Linux 的 /proc/stat 累计值，留给下一次读数算平均
    var cpuTicks: String?
    var memory: VpsUsagePair?
    var swap: VpsUsagePair?
    /// 根分区（macOS 为数据卷）
    var disk: VpsUsagePair?
    /// 开机以来的累计字节，以及相对上一次读数算出的每秒速率；第一次读数没有速率
    var network: SSHThroughput?
    var diskIO: SSHThroughput?
    var fetchedAt: Date
}

/// 一对方向的流量。网络：incoming 下载、outgoing 上传；磁盘：incoming 读、outgoing 写。
struct SSHThroughput: Equatable {
    var incomingTotal: Int64
    var outgoingTotal: Int64
    var incomingPerSecond: Double?
    var outgoingPerSecond: Double?
}

/// 在一台服务器上执行一段 POSIX sh 脚本并取回标准输出。同步阻塞，只能在后台队列调用。
protocol SSHTransport {
    func run(_ script: String, on server: SSHServer, timeout: TimeInterval,
             operation: CancellableOperation?) -> Result<Data, SSHFailure>
    /// 刚连上的这台服务器在 known_hosts 里的公钥，格式见 `SSHServer.hostKeys`
    func hostKeys(of server: SSHServer) -> String?
}

extension SSHTransport {
    func hostKeys(of server: SSHServer) -> String? { nil }
}
