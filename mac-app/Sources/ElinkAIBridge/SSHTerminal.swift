import AppKit

/// 在用户的终端 App 里登录一台 SSH 服务器。
///
/// 写一个 `.command` 文件交给系统打开：不用申请控制其他 App 的权限，换过默认终端的也照样生效。
/// 文件里没有密码和口令，需要时由 ssh 在终端里问。
enum SSHTerminal {
    static func open(_ server: SSHServer) -> Bool {
        // 文件由脚本自己删，这里不能删：终端是之后才去读的
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("elink-ssh-\(UUID().uuidString).command")
        guard FileManager.default.createFile(atPath: file.path, contents: Data(script(for: server).utf8),
                                             attributes: [.posixPermissions: 0o700]) else { return false }
        if NSWorkspace.shared.open(file) { return true }
        try? FileManager.default.removeItem(at: file)
        return false
    }

    static func script(for server: SSHServer) -> String {
        // 逐字节替换：引号后面跟着组合重音时，默认的匹配会漏掉它，shell 却仍当它是引号
        let command = arguments(for: server).map {
            "'" + $0.replacingOccurrences(of: "'", with: "'\\''", options: .literal) + "'"
        }
        return """
        #!/bin/sh
        rm -f "$0"
        exec /usr/bin/ssh \(command.joined(separator: " "))

        """
    }

    /// 登录方式与读取状态时一致，保证连的是同一台；主机密钥不自动接受，由用户在终端里确认。
    static func arguments(for server: SSHServer) -> [String] {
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
        arguments += options.flatMap { ["-o", $0] }
        // 自动模式下 22 是没改过的默认值，写出来会盖掉配置里给这台主机设的 Port
        if server.auth != .automatic || server.port != 22 { arguments += ["-p", String(server.port)] }
        return arguments + ["-l", server.user, "--", server.host]
    }
}
