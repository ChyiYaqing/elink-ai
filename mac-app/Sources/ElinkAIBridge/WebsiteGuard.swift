import Foundation
import Network

/// 本地接口没有登录，浏览器里打开的任何网页都可能来调用。
enum WebsiteGuard {
    /// 只在局域网内解析的名字。
    private static let localSuffixes = [".local", ".lan", ".internal", ".home.arpa"]

    /// 请求是否可能来自网页。浏览器跨站 POST 一定带 `Origin`；DNS 重绑定读取时可以不带，
    /// 但 `Host` 必须是攻击者的公网域名，而我们自己的客户端只用 IP 或局域网名字。
    static func isFromWebsite(_ headers: [String: String]) -> Bool {
        headers["origin"] != nil || headers["host"].map { !isLocalName($0) } ?? false
    }

    private static func isLocalName(_ host: String) -> Bool {
        var name = host.hasPrefix("[")
            ? String(host.dropFirst().prefix { $0 != "]" })
            : String(host.prefix { $0 != ":" })
        while name.hasSuffix(".") { name.removeLast() }
        name = name.lowercased()
        return !name.contains(".") || IPv4Address(name) != nil || IPv6Address(name) != nil
            || localSuffixes.contains { name.hasSuffix($0) }
    }
}
