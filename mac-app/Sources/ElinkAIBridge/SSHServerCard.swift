import SwiftUI

/// 一台 SSH 服务器的状态卡，与旁边的 KiwiVM 卡同一套外观。
///
/// 只认传进来的值，不认监控器：每一种状态都能单独渲染和断言。
struct SSHServerCard: View {
    enum Status { case connecting, online, failed }

    let server: SSHServer
    let reading: SSHReading?
    let failure: SSHFailure?
    let theme: PanelTheme
    /// 同一台服务器存了几条时显示的登录方式
    var loginLabel: String?
    /// 终端开着，按钮会回到它
    var terminalOpen = false
    var onOpenTerminal: () -> Void = {}
    var onEdit: () -> Void = {}
    var onDelete: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let failure {
                failureNotice(failure)
            } else if reading == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(tr("正在读取第一次状态…", "Waiting for the first reading…"))
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textTertiary)
                }
            }
            if let reading {
                metrics(reading)
                    // 旧读数压暗，不能让人当成现在的状态
                    .opacity(failure == nil ? 1 : 0.5)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    // MARK: - 头部

    private var header: some View {
        let status = Self.status(reading: reading, failure: failure)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(server.name)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .help(server.name)
                Spacer(minLength: 0)
                StateBadge(text: Self.statusText(status), color: statusColor(status))
                    .fixedSize()
                Button(action: onOpenTerminal) {
                    Image(systemName: "terminal")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(terminalOpen ? theme.controlAccent : theme.textSecondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(terminalOpen ? tr("回到终端", "Return to Terminal") : tr("打开终端", "Open Terminal"))
                .accessibilityLabel(terminalOpen ? tr("回到 \(server.name) 的终端", "Return to the terminal for \(server.name)")
                                                 : tr("打开 \(server.name) 的终端", "Open a terminal for \(server.name)"))
                Menu {
                    Button(tr("编辑…", "Edit…"), action: onEdit)
                    Button(tr("删除…", "Delete…"), role: .destructive, action: onDelete)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.textTertiary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(tr("\(server.name) 的操作", "Actions for \(server.name)"))
            }
            HStack(spacing: 8) {
                Text(server.address)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(server.address)
                if let loginLabel {
                    Text(loginLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textTertiary)
                        .fixedSize()
                }
            }
            if let os = reading?.os, !os.isEmpty {
                Text(os)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(1)
                    .help(os)
            }
        }
    }

    private func failureNotice(_ failure: SSHFailure) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(Self.notice(for: failure, server: server))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.statusWarning)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let reading {
                SSHReadingAge(date: reading.fetchedAt) { tr("下面是 \($0)的读数", "Showing the reading from \($0)") }
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary)
            }
            if Self.fixedByEditing(failure) {
                PillButton(title: tr("修改登录信息", "Edit Login"), icon: "pencil", theme: theme, action: onEdit)
                    .padding(.top, 4)
            }
        }
    }

    // MARK: - 读数

    private func metrics(_ reading: SSHReading) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                loadGauge(reading)
                memoryGauge(reading.memory)
            }
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                UsageBarRow(label: "CPU", percent: reading.cpuPercent,
                            value: SSHFormat.percent(reading.cpuPercent), theme: theme,
                            waiting: reading.cpuIOWaitPercent, detail: SSHFormat.cpuDetail(reading))
                UsageBarRow(label: tr("磁盘", "Disk"), percent: reading.disk?.usedPercent,
                            value: reading.disk.map(VpsFormat.pair) ?? SSHFormat.missing, theme: theme)
                UsageBarRow(label: "Swap", percent: reading.swap?.usedPercent,
                            value: reading.swap.map(VpsFormat.pair) ?? SSHFormat.missing, theme: theme)
            }
            PanelDivider(theme: theme)
            throughput(reading)
            PanelDivider(theme: theme)
            HStack(spacing: 8) {
                Text(tr("已运行 \(SSHFormat.uptime(reading.uptimeSeconds))",
                        "Up \(SSHFormat.uptime(reading.uptimeSeconds))"))
                Spacer(minLength: 0)
                if failure == nil {
                    SSHReadingAge(date: reading.fetchedAt) { tr("\($0)读取", "Read \($0)") }
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(theme.textTertiary)
            .lineLimit(1)
        }
    }

    /// 从外到内是 1、5、15 分钟，按核数换算：满一圈表示每个核都占满。
    private func loadGauge(_ reading: SSHReading) -> some View {
        let labels = [tr("1 分", "1m"), tr("5 分", "5m"), tr("15 分", "15m")]
        let values = (0..<3).map { $0 < reading.load.count ? reading.load[$0] : nil }
        return gauge(title: reading.cores > 0
                        ? tr("负载 · \(reading.cores) 核", "Load · \(reading.cores) cores") : tr("负载", "Load")) {
            ZStack {
                ForEach(0..<3, id: \.self) { index in
                    ring(SSHFormat.loadFraction(values[index], cores: reading.cores), width: 4)
                        .opacity(Self.ringOpacity[index])
                        .padding(CGFloat(index) * 6)
                }
            }
        } rows: {
            // 数字紧跟名称，不撑满整列，否则两边看着不是一组
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                ForEach(0..<3, id: \.self) { index in
                    GridRow {
                        Text(labels[index]).foregroundStyle(theme.textTertiary)
                        Text(SSHFormat.load(values[index])).monospacedDigit().foregroundStyle(theme.textSecondary)
                            .gridColumnAlignment(.trailing)
                    }
                }
            }
            .font(.system(size: 11))
            .lineLimit(1)
            .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("平均负载，\(reading.cores) 核", "Load average, \(reading.cores) cores"))
        .accessibilityValue(zip(labels, values).map { "\($0) \(SSHFormat.load($1))" }.joined(separator: ", "))
    }

    private static let ringOpacity = [1, 0.75, 0.5]

    private func memoryGauge(_ memory: VpsUsagePair?) -> some View {
        let percent = SSHFormat.percent(memory?.usedPercent)
        return gauge(title: tr("内存", "Memory")) {
            ring(memory.map { SSHFormat.fraction($0.usedPercent) }, width: 5)
                .overlay {
                    Text(percent)
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(theme.textPrimary)
                }
        } rows: {
            // 最窄的一列放不下「名称 + 数字」，改成上下两行「已用 / 总量」
            VStack(alignment: .leading, spacing: 2) {
                if let memory {
                    Text(SSHFormat.bytes(Double(memory.usedBytes))).foregroundStyle(theme.textSecondary)
                    Text("/ " + SSHFormat.bytes(Double(memory.totalBytes))).foregroundStyle(theme.textTertiary)
                }
            }
            .font(.system(size: 11))
            .monospacedDigit()
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("内存", "Memory"))
        .accessibilityValue(memory.map { "\(percent), \(VpsFormat.pair($0))" } ?? tr("无读数", "no reading"))
    }

    private func gauge<Ring: View, Rows: View>(title: String, @ViewBuilder ring: () -> Ring,
                                               @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1)
            HStack(spacing: 8) {
                ring().frame(width: 48, height: 48)
                rows()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func ring(_ fraction: Double?, width: CGFloat) -> some View {
        ZStack {
            Circle().strokeBorder(theme.progressTrack, lineWidth: width)
            if let fraction, fraction > 0 {
                Circle().inset(by: width / 2)
                    .trim(from: 0, to: fraction)
                    .stroke(theme.statusColor(usedPercent: fraction * 100),
                            style: StrokeStyle(lineWidth: width, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
    }

    private func throughput(_ reading: SSHReading) -> some View {
        let network = reading.network, disk = reading.diskIO
        let upload = flow(tr("上传", "Upload"), "arrow.up", network?.outgoingPerSecond, network?.outgoingTotal)
        let download = flow(tr("下载", "Download"), "arrow.down", network?.incomingPerSecond, network?.incomingTotal)
        let read = flow(tr("磁盘读取", "Disk read"), "internaldrive", disk?.incomingPerSecond, disk?.incomingTotal)
        let write = flow(tr("磁盘写入", "Disk write"), "internaldrive", disk?.outgoingPerSecond,
                         disk?.outgoingTotal)
        // 左列网络，右列磁盘，与上面的负载和内存对齐
        return HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 12) { upload; download }
            VStack(spacing: 12) { read; write }
        }
    }

    private func flow(_ title: String, _ symbol: String, _ rate: Double?, _ total: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).accessibilityHidden(true)
                Text(title).font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(theme.textTertiary)
            Text(rate.map { SSHFormat.bytes($0) + "/s" } ?? SSHFormat.missing)
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(theme.textPrimary)
            Text(SSHFormat.sinceBoot(total))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(theme.textTertiary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(minWidth: 104, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: - 状态与文案

    static func status(reading: SSHReading?, failure: SSHFailure?) -> Status {
        if failure != nil { return .failed }
        return reading == nil ? .connecting : .online
    }

    static func statusText(_ status: Status) -> String {
        switch status {
        case .connecting: return tr("连接中", "connecting")
        case .online: return tr("在线", "online")
        case .failed: return tr("读取失败", "failed")
        }
    }

    private func statusColor(_ status: Status) -> Color {
        switch status {
        case .connecting: return theme.statusInfo
        case .online: return theme.statusHealthy
        case .failed: return theme.statusCritical
        }
    }

    /// 改表单就能解决的失败，卡片上直接给编辑按钮。
    static func fixedByEditing(_ failure: SSHFailure) -> Bool {
        switch failure {
        case .invalid, .authentication, .keyUnreadable, .passphrase, .hostKeyUnverified: return true
        case .hostKeyChanged, .unreachable, .timedOut, .unsupportedSystem, .malformed: return false
        }
    }

    /// 每种原因各说一句该改哪里：把密码错说成连不上，会让人白查半天网络。
    static func notice(for failure: SSHFailure, server: SSHServer) -> String {
        switch failure {
        case .invalid(let message):
            return message
        case .authentication:
            switch server.auth {
            case .automatic:
                return tr("自动登录没有成功：ssh-agent 和默认私钥都不被接受，请改用密码或指定私钥。",
                          "Automatic login failed: the server accepted neither ssh-agent nor your default keys. Use a password or choose a key.")
            case .password:
                return tr("用户名或密码不对，请检查后重填。",
                          "Wrong user name or password. Check them and try again.")
            case .key:
                return tr("服务器不接受这把私钥，请确认用户名，以及公钥已加入服务器的 ~/.ssh/authorized_keys。",
                          "The server rejected this key. Check the user name, and that the public key is in ~/.ssh/authorized_keys on the server.")
            }
        case .keyUnreadable:
            return tr("读不了私钥文件。请确认文件还在，并且选的是私钥，不是 .pub 公钥。从其他设备同步来的服务器，要在这台 Mac 上选一次私钥。",
                      "Cannot read the key file. Check that it still exists and is the private key, not the .pub file. A server synced from another device needs a key chosen on this Mac once.")
        case .passphrase:
            return tr("私钥需要口令，但口令没填或不对。", "The key needs a passphrase, and it is missing or wrong.")
        case .hostKeyChanged:
            return tr("服务器的主机密钥变了，可能是重装过系统，也可能有人冒充。先核实，再在终端运行 \(forgetHostCommand(server))，然后编辑并重新保存这台服务器。",
                      "The server's host key changed: it was reinstalled, or someone is impersonating it. Verify first, then run in Terminal: \(forgetHostCommand(server)), and edit and save this server again.")
        case .hostKeyUnverified:
            return tr("这台服务器是从其他设备同步来的，还没有核实过主机密钥，所以没有把密码发出去。确认当前网络能连到它，再打开编辑并重新保存一次。",
                      "This server was synced from another device and its host key is not verified yet, so the password was not sent. Make sure this network reaches the right server, then edit and save it again.")
        case .unreachable:
            return tr("连不上 \(server.host) 的 \(server.port) 端口，请检查地址、端口和网络。",
                      "Cannot reach \(server.host) on port \(server.port). Check the address, port and network.")
        case .timedOut:
            return tr("连接超时，服务器没有回应。请检查它是否开机，以及防火墙和 VPN。",
                      "Timed out with no reply. Check that the server is on, and any firewall or VPN.")
        case .unsupportedSystem:
            return tr("已登录，但这台不是 Linux 或 macOS，读不了状态。",
                      "Logged in, but this is not Linux or macOS, so its status cannot be read.")
        case .malformed:
            return tr("已登录，但返回的内容看不懂。请检查登录脚本是否会输出额外文字。",
                      "Logged in, but the reply was unreadable. Check whether a login script prints extra text.")
        }
    }

    /// 非 22 端口在 known_hosts 里记作 [host]:port；zsh 会展开方括号，所以加引号。
    static func forgetHostCommand(_ server: SSHServer) -> String {
        server.port == 22 ? "ssh-keygen -R \(server.host)" : "ssh-keygen -R '[\(server.host)]:\(server.port)'"
    }
}

/// 读数的年龄。自己计时，不依赖下一次读数来刷新。
private struct SSHReadingAge: View {
    let date: Date
    let text: (String) -> String

    var body: some View {
        TimelineView(.periodic(from: date, by: 1)) { context in
            Text(text(SSHFormat.ago(context.date.timeIntervalSince(date)))).monospacedDigit()
        }
    }
}

/// SSH 卡片上的数字。没有读数一律写「—」，不写 0。
enum SSHFormat {
    static let missing = "—"

    /// 速率常常只有几 KB，`VpsFormat` 最小到 M，所以另写一份。
    static func bytes(_ value: Double) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var value = value, index = 0
        while value >= 999.5, index < units.count - 1 {
            value /= 1024
            index += 1
        }
        return String(format: index == 0 || value >= 99.95 ? "%.0f %@" : "%.1f %@", value, units[index])
    }

    static func sinceBoot(_ total: Int64?) -> String {
        guard let total else { return tr("开机以来 \(missing)", "\(missing) since boot") }
        let text = bytes(Double(total))
        return tr("开机以来 \(text)", "\(text) since boot")
    }

    static func percent(_ value: Double?) -> String {
        value.map { "\(Int($0.rounded()))%" } ?? missing
    }

    /// CPU 一行的说明；没有等磁盘这一项（macOS）时不需要
    static func cpuDetail(_ reading: SSHReading) -> String? {
        reading.cpuIOWaitPercent.map {
            tr("计算 \(percent(reading.cpuPercent)) · 等磁盘 \(percent($0))",
               "Computing \(percent(reading.cpuPercent)) · Waiting for disk \(percent($0))")
        }
    }

    static func load(_ value: Double?) -> String {
        value.map { String(format: $0 < 9.995 ? "%.2f" : $0 < 99.95 ? "%.1f" : "%.0f", $0) } ?? missing
    }

    static func fraction(_ percent: Double) -> Double { min(1, max(0, percent / 100)) }

    static func loadFraction(_ load: Double?, cores: Int) -> Double? {
        guard let load, cores > 0 else { return nil }
        return fraction(load / Double(cores) * 100)
    }

    static func uptime(_ seconds: Double?) -> String {
        guard let seconds else { return missing }
        let minutes = Int(seconds / 60)
        let (days, hours) = (minutes / 1440, minutes / 60 % 24)
        if days > 0 { return tr("\(days) 天 \(hours) 小时", "\(days)d \(hours)h") }
        if hours > 0 { return tr("\(hours) 小时 \(minutes % 60) 分钟", "\(hours)h \(minutes % 60)m") }
        return tr("\(minutes) 分钟", "\(minutes)m")
    }

    static func ago(_ seconds: TimeInterval) -> String {
        let seconds = Int(max(0, seconds))
        if seconds < 60 { return tr("\(seconds) 秒前", "\(seconds)s ago") }
        if seconds < 3600 { return tr("\(seconds / 60) 分钟前", "\(seconds / 60)m ago") }
        if seconds < 86400 { return tr("\(seconds / 3600) 小时前", "\(seconds / 3600)h ago") }
        return tr("\(seconds / 86400) 天前", "\(seconds / 86400)d ago")
    }
}
