import Foundation

/// 8765 端口没有登录，只能靠来源地址决定谁能用。
enum BridgeAccess {
    /// 另外允许读取状态的地址，逗号分隔。给另一台机器上的 elink-tui 或 MCP 用，只能用 `defaults write` 设置。
    private static let allowedKey = "elink_bridge_allowed_ips"

    static var allowedIPs: [String] {
        (UserDefaults.standard.string(forKey: allowedKey) ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    static func isLocal(_ peer: String) -> Bool { peer == "::1" || peer.hasPrefix("127.") }

    /// `deviceHost` 是已配置的电子纸地址，没有启用设备连接时传空字符串。
    static func canReadStatus(_ peer: String, deviceHost: String, allowed: [String]) -> Bool {
        isLocal(peer) || isDevice(peer, host: deviceHost) || (!peer.isEmpty && allowed.contains(peer))
    }

    static func isDevice(_ peer: String, host: String) -> Bool {
        let host = URLComponents(string: "http://" + DeviceClient.normalizedHost(host))?.host ?? ""
        return !peer.isEmpty && peer == host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    /// 只有 `allow` 认可的来源才执行 `route`。
    static func limit(_ allow: @escaping (String) -> Bool, _ route: @escaping HTTPServer.Route) -> HTTPServer.Route {
        { allow($0.peer) ? route($0) : .error("this address is not allowed", status: 403) }
    }
}
