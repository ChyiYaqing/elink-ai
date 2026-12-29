import Foundation

/// SSH 服务器列表和登录信息的落点：本机 `usage.db`，不用 Keychain 的理由见 `KiwiVMCredentialStore`。
struct SSHServerStore {
    static let maxServers = 32

    let store: UsageStore

    /// 读不出来时返回空列表；`save` 和 `remove` 会另外报错，不会拿空列表盖掉原来的内容。
    func load() -> [SSHServer] { (try? rows()) ?? [] }

    /// 新增或按 id 覆盖。返回规整后的内容。
    @discardableResult
    func save(_ server: SSHServer) throws -> SSHServer {
        let server = try Self.validated(server)
        var rows = try rows()
        if let index = rows.firstIndex(where: { $0.id == server.id }) {
            rows[index] = server
        } else {
            guard rows.count < Self.maxServers else {
                throw SSHFailure.invalid(tr("最多只能添加 \(Self.maxServers) 台服务器",
                                            "At most \(Self.maxServers) servers can be added"))
            }
            rows.append(server)
        }
        try write(rows)
        return server
    }

    func remove(id: String) throws {
        try write(rows().filter { $0.id != id })
    }

    private func rows() throws -> [SSHServer] {
        guard let data = store.sshServersData(),
              let rows = data.isEmpty ? [] : try? JSONDecoder().decode([SSHServer].self, from: data) else {
            throw SSHFailure.invalid(tr("已保存的服务器列表读取失败，未做任何改动",
                                        "The saved server list could not be read; nothing was changed"))
        }
        return rows
    }

    private func write(_ rows: [SSHServer]) throws {
        guard store.saveSSHServersData(rows.isEmpty ? Data() : try JSONEncoder().encode(rows)) else {
            throw SSHFailure.invalid(tr("无法写入本机数据库，改动未保存",
                                        "Could not write to the local database; the change was not saved"))
        }
    }

    // MARK: - 校验

    /// 去空白、补默认名称并检查各字段；不合法时抛 `SSHFailure.invalid`。
    static func validated(_ server: SSHServer) throws -> SSHServer {
        func check(_ valid: Bool, _ zh: String, _ en: String) throws {
            if !valid { throw SSHFailure.invalid(tr(zh, en)) }
        }
        func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

        var server = server
        server.host = trimmed(server.host)
        if server.host.hasPrefix("["), server.host.hasSuffix("]"), server.host.contains(":") {
            server.host = String(server.host.dropFirst().dropLast())
        }
        server.name = trimmed(server.name)
        if server.name.isEmpty { server.name = server.host }
        server.user = trimmed(server.user)
        try check(isHost(server.host), "主机地址无效，请填写主机名或 IP，不带端口",
                  "Invalid host. Enter a host name or IP address without a port")
        try check((1...65535).contains(server.port), "端口必须在 1 到 65535 之间",
                  "The port must be between 1 and 65535")
        try check(isUser(server.user), "用户名为空或含有不支持的字符",
                  "The user name is empty or contains unsupported characters")

        // ssh 会改写主机名再拿去提示密码，askpass 要对得上。自动模式不动：配置里的别名区分大小写。
        if server.auth != .automatic { server.host = canonical(server.host) }

        if server.auth != .password { server.password = "" }
        if server.auth != .key {
            server.keyPath = ""
            server.passphrase = ""
        }
        switch server.auth {
        case .automatic:
            break
        case .password:
            try check(!server.password.isEmpty, "请填写密码", "Enter the password")
            try check(isSecret(server.password), "密码过长或含有换行", "The password is too long or contains a line break")
        case .key:
            server.keyPath = (trimmed(server.keyPath) as NSString).expandingTildeInPath
            try check(server.keyPath.hasPrefix("/") && isReadableFile(server.keyPath),
                      "私钥文件不存在或无法读取", "The private key file does not exist or cannot be read")
            // ssh 会展开路径里的 ${变量}，而且没有办法转义。
            try check(!server.keyPath.contains("${") && !hasControlCharacter(server.keyPath),
                      "私钥路径含有不支持的字符", "The private key path contains unsupported characters")
            try check(isSecret(server.passphrase), "私钥口令过长或含有换行",
                      "The passphrase is too long or contains a line break")
        }
        return server
    }

    static func isReadableFile(_ path: String) -> Bool {
        let path = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
            && FileManager.default.isReadableFile(atPath: path)
    }

    /// 主机名会成为 ssh 的参数，还可能被用户配置里的 ProxyCommand 拼进 shell，所以只放行白名单。
    private static func isHost(_ host: String) -> Bool {
        var address = in6_addr()
        // inet_pton 会放行 fe80::1%en0，而 % 在 ssh 配置里有特殊含义。
        if host.contains(":") { return !host.contains("%") && inet_pton(AF_INET6, host, &address) == 1 }
        // 全是数字和点的按 IPv4 检查，否则 ssh 会把 "1234" 当成一个 32 位地址。
        if host.allSatisfy({ $0 == "." || ("0"..."9").contains($0) }) {
            return inet_pton(AF_INET, host, &address) == 1
        }
        return host.utf8.count <= 253
            && host.range(of: "^[A-Za-z0-9_][A-Za-z0-9._-]*$", options: .regularExpression) != nil
    }

    private static func canonical(_ host: String) -> String {
        var address = in6_addr()
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_pton(AF_INET6, host, &address) == 1,
              inet_ntop(AF_INET6, &address, &text, socklen_t(text.count)) != nil else { return host.lowercased() }
        return String(cString: text)
    }

    /// 用户名同样会经过 ProxyCommand 的 %r。保留 `@` 和 `\`，域账号和部分跳板机要用。
    private static func isUser(_ user: String) -> Bool {
        !user.isEmpty && !user.hasPrefix("-") && !user.hasSuffix("\\")
            && user.unicodeScalars.allSatisfy { (33...126).contains($0.value) && !"'\"`$%;&<>|(){}".unicodeScalars.contains($0) }
    }

    /// ssh 只取 askpass 输出的第一行，最多 1023 字节；多出来的会被悄悄截掉。
    private static func isSecret(_ value: String) -> Bool {
        value.utf8.count < 1024 && !hasControlCharacter(value)
    }

    private static func hasControlCharacter(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
}
