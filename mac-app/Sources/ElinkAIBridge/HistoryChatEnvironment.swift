import CFNetwork
import Foundation

enum HistoryChatEnvironment {
    static func current() -> [String: String] {
        let base = ProcessInfo.processInfo.environment
        let settings = hasProxy(base) ? nil : CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]
        return make(base, systemProxy: settings ?? [:], home: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    private static func hasProxy(_ environment: [String: String]) -> Bool {
        environment.keys.contains { ["http_proxy", "https_proxy", "all_proxy"].contains($0.lowercased()) }
    }

    static func make(_ base: [String: String], systemProxy: [String: Any], home: String) -> [String: String] {
        let sessionKeys: Set<String> = ["ENTRYPOINT", "SSE_PORT", "SDK_CLIENT_TYPE", "IS_SUBPROCESS", "IS_COWORK",
                                        "REMOTE", "PARENT_PID", "TASK_LIST_ID", "BRIDGE_SESSION_ID"]
        let environment = base.filter { key, _ in
            // 历史只从默认目录扫描，CLI 必须读写同一份，否则找不到会话或用错配置。
            guard !["CLAUDECODE", "CODEX_HOME", "CLAUDE_CONFIG_DIR", "GROK_HOME"].contains(key) else { return false }
            guard key.hasPrefix("CLAUDE_CODE_") else { return true }
            let name = String(key.dropFirst("CLAUDE_CODE_".count))
            return !sessionKeys.contains(name) && !name.split(separator: "_").contains("SESSION")
        }
        var result = environment
        var paths = (base["PATH"] ?? "").split(separator: ":").map(String.init)
        for path in [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] {
            if !paths.contains(path) { paths.append(path) }
        }
        result["PATH"] = paths.joined(separator: ":")

        guard !hasProxy(base) else { return result }
        for (key, variable, scheme) in [("HTTP", "HTTP_PROXY", "http"), ("HTTPS", "HTTPS_PROXY", "http"),
                                         ("SOCKS", "ALL_PROXY", "socks5")] {
            guard (systemProxy[key + "Enable"] as? NSNumber)?.boolValue == true,
                  let host = systemProxy[key + "Proxy"] as? String, !host.isEmpty,
                  let port = systemProxy[key + "Port"] as? Int, (1...65_535).contains(port) else { continue }
            var components = URLComponents()
            components.scheme = scheme
            components.host = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            components.port = port
            if let url = components.url?.absoluteString {
                result[variable] = url
                result[variable.lowercased()] = url
            }
        }

        var exceptions: [String] = []
        var seen = Set<String>()
        let existing = [base["NO_PROXY"], base["no_proxy"]].compactMap { $0 }.flatMap {
            $0.split(separator: ",").map(String.init)
        }
        for entry in existing + (systemProxy["ExceptionsList"] as? [String] ?? []) + ["localhost", "127.0.0.1"] {
            let name = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, seen.insert(name.lowercased()).inserted { exceptions.append(name) }
        }
        result["NO_PROXY"] = exceptions.joined(separator: ",")
        result["no_proxy"] = result["NO_PROXY"]
        return result
    }
}
