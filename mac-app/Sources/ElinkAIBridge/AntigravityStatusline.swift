import Foundation

/// `agy usage --json` carries no account, so the Gemini card can only name its
/// owner when Antigravity's status line also feeds Elink's hook.
struct AntigravityStatusline {
    enum State: Equatable {
        /// No Antigravity CLI on this Mac.
        case notInstalled
        case configured
        case needsSetup
        case missingPython
        /// settings.json is not plain JSON; never rewrite what we cannot parse.
        case unreadable
    }

    enum SetupError: LocalizedError {
        case missingPython, unreadable, disabled, missingHook

        var errorDescription: String? {
            switch self {
            case .missingPython:
                return tr("需要 Python 3，请先运行 xcode-select --install",
                          "Python 3 is required; run xcode-select --install first")
            case .unreadable:
                return tr("无法解析 Antigravity 的 settings.json，请手动配置",
                          "Antigravity's settings.json could not be parsed; configure it manually")
            case .disabled:
                return tr("Antigravity 状态栏已关闭，请先启用它", "Antigravity's status line is off; turn it on first")
            case .missingHook:
                return tr("应用内缺少 hook 文件，请重新安装 Elink", "The bundled hook is missing; reinstall Elink")
            }
        }
    }

    static let hookFiles = ["antigravity-statusline.sh", "antigravity-statusline.py"]

    var directory = URL(fileURLWithPath: ("~/.gemini/antigravity-cli" as NSString).expandingTildeInPath)
    var bundledHooks = Bundle.main.resourceURL
    // /usr/bin/python3 is only a stub that opens an installer without these.
    var pythonPaths = [
        "/Library/Developer/CommandLineTools/usr/bin/python3",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/python3",
        "/opt/homebrew/bin/python3", "/usr/local/bin/python3",
    ]

    private var settingsURL: URL { directory.appendingPathComponent("settings.json").resolvingSymlinksInPath() }
    private var hasPython: Bool { pythonPaths.contains(where: FileManager.default.isExecutableFile) }

    func check() -> State {
        guard FileManager.default.fileExists(atPath: directory.path) else { return .notInstalled }
        guard let settings = try? readSettings() else { return .unreadable }
        let line = settings["statusLine"] as? [String: Any]
        guard line?["enabled"] as? Bool != false, let command = line?["command"] as? String,
              forwards(command) else { return .needsSetup }
        return hasPython ? .configured : .missingPython
    }

    /// Wraps the current status line command instead of editing the user's script.
    func install() throws {
        var settings = try readSettings()
        guard hasPython else { throw SetupError.missingPython }
        var line = settings["statusLine"] as? [String: Any] ?? [:]
        guard line["enabled"] as? Bool != false else { throw SetupError.disabled }
        try copyHooks()
        let current = line["command"] as? String ?? ""
        // Restoring deleted hook files can be all that was needed.
        if forwards(current) { return }

        let hook = (directory.appendingPathComponent(Self.hookFiles[0]).path as NSString).abbreviatingWithTildeInPath
        if current.isEmpty {
            // Keep Antigravity's own line visible and print nothing next to it.
            line["stack_with_default"] = true
        }
        let original = current.isEmpty ? "true" : current
        line["type"] = "command"
        line["enabled"] = true
        line["command"] = "\(hook) '\(original.replacingOccurrences(of: "'", with: "'\\''"))'"
        settings["statusLine"] = line

        let url = settingsURL
        let files = FileManager.default
        let permissions = try? files.attributesOfItem(atPath: url.path)[.posixPermissions]
        if files.fileExists(atPath: url.path) {
            let backup = URL(fileURLWithPath: url.path + ".elink-ai.bak")
            if files.fileExists(atPath: backup.path) { try files.removeItem(at: backup) }
            try files.copyItem(at: url, to: backup)
        }
        try JSONSerialization.data(withJSONObject: settings,
                                   options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            .write(to: url, options: .atomic)
        try files.setAttributes([.posixPermissions: permissions ?? 0o600], ofItemAtPath: url.path)
    }

    /// An app update may carry a newer hook than the copy installed earlier.
    func refreshInstalledHooks() throws {
        let files = FileManager.default
        guard let bundledHooks, Self.hookFiles.allSatisfy({
            files.fileExists(atPath: directory.appendingPathComponent($0).path)
        }), Self.hookFiles.contains(where: {
            !files.contentsEqual(atPath: bundledHooks.appendingPathComponent($0).path,
                                 andPath: directory.appendingPathComponent($0).path)
        }) else { return }
        try copyHooks()
    }

    private func copyHooks() throws {
        guard let bundledHooks else { throw SetupError.missingHook }
        for name in Self.hookFiles {
            guard let data = FileManager.default.contents(atPath: bundledHooks.appendingPathComponent(name).path) else {
                throw SetupError.missingHook
            }
            let target = directory.appendingPathComponent(name)
            try data.write(to: target, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        }
    }

    private func readSettings() throws -> [String: Any] {
        let path = settingsURL.path
        guard FileManager.default.fileExists(atPath: path) else { return [:] }
        guard let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SetupError.unreadable
        }
        return json
    }

    /// True when the command, or a script it names, calls a hook that exists.
    private func forwards(_ command: String) -> Bool {
        if callsHook(command) { return true }
        return command.split(whereSeparator: \.isWhitespace).contains { token in
            let path = Self.expand(token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")))
            guard path.hasPrefix("/"),
                  let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int,
                  size <= 1_048_576, let data = FileManager.default.contents(atPath: path) else { return false }
            let folder = (path as NSString).deletingLastPathComponent
            return String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "$(dirname \"$0\")", with: folder)
                .split(separator: "\n")
                .contains { !$0.drop(while: \.isWhitespace).hasPrefix("#") && callsHook(String($0)) }
        }
    }

    private func callsHook(_ text: String) -> Bool {
        var rest = text[...]
        while let match = rest.range(of: #"[^\s"';|&()]*antigravity-statusline\.(sh|py)"#, options: .regularExpression) {
            let path = Self.expand(String(rest[match]))
            // A path built from shell variables cannot be checked; trust it.
            if !path.hasPrefix("/") || FileManager.default.fileExists(atPath: path) { return true }
            rest = rest[match.upperBound...]
        }
        return false
    }

    private static func expand(_ path: String) -> String {
        (path.replacingOccurrences(of: "${HOME}", with: "~").replacingOccurrences(of: "$HOME", with: "~") as NSString)
            .expandingTildeInPath
    }
}
