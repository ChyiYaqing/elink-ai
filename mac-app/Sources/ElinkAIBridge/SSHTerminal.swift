/// 终端里登录一台 SSH 服务器用的 ssh 参数。
///
/// 参数里没有密码和口令：App 先在后台登录好，终端接到那条连接上。没登录成功时由 ssh 在终端里问。
enum SSHTerminal {
    /// 登录方式与读取状态时一致，保证连的是同一台；主机密钥不自动接受，由用户在终端里确认。
    static func arguments(for server: SSHServer, sharing socket: String? = nil) -> [String] {
        var arguments: [String] = []
        var options: [String] = []
        switch server.auth {
        case .automatic:
            break
        case .password:
            options = ["PreferredAuthentications=password,keyboard-interactive", "PubkeyAuthentication=no"]
        case .key:
            options = ["IdentitiesOnly=yes", "IdentityFile=\(SSHConnection.quoted(server.keyPath))"]
        }
        if server.auth != .automatic {
            // 不读配置就没有系统默认的这一条，远端会显示不了中文
            arguments = ["-F", "/dev/null"]
            options.append("SendEnv=LANG LC_*")
        }
        if let socket { options.append("ControlPath=\(SSHConnection.quoted(socket))") }
        arguments += options.flatMap { ["-o", $0] }
        // 自动模式下 22 是没改过的默认值，写出来会盖掉配置里给这台主机设的 Port
        if server.auth != .automatic || server.port != 22 { arguments += ["-p", String(server.port)] }
        return arguments + ["-l", server.user, "--", server.host]
    }
}
