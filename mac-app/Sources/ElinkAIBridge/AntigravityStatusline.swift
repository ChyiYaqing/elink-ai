import CryptoKit
import Foundation

/// `agy usage --json` carries no account, so the Gemini card can only name its
/// owner when Antigravity's status line also feeds Elink's hook.
struct AntigravityStatusline {
    enum State: Equatable {
        /// No Antigravity CLI on this Mac.
        case notInstalled
        case configured
        case needsSetup
        case disabled, missingPython, missingHook, hookConflict
        /// Never rewrite malformed settings or a non-object statusLine.
        case unreadable

        var error: SetupError? {
            switch self {
            case .disabled: return .disabled
            case .missingPython: return .missingPython
            case .missingHook: return .missingHook
            case .hookConflict: return .hookConflict
            case .unreadable: return .unreadable
            case .notInstalled, .configured, .needsSetup: return nil
            }
        }
    }

    enum SetupError: LocalizedError {
        case missingPython, unreadable, disabled, missingHook, hookConflict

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
            case .hookConflict:
                return tr("已有同名脚本或符号链接，请手动接入 Elink", "Existing hook files or links found. Configure Elink manually.")
            case .missingHook:
                return tr("应用内缺少 hook 文件，请重新安装 Elink", "The bundled hook is missing; reinstall Elink")
            }
        }
    }

    static let hookFiles = ["antigravity-statusline.sh", "antigravity-statusline.py"]

    var directory = URL(fileURLWithPath: ("~/.gemini/antigravity-cli" as NSString).expandingTildeInPath)
    var bundledHooks = Bundle.main.resourceURL
    var version = AppInfo.version
    var pythonPaths = pythonCandidates(path: ProcessInfo.processInfo.environment["PATH"] ?? "")

    private var settingsURL: URL { directory.appendingPathComponent("settings.json").resolvingSymlinksInPath() }

    // Match find_python in the hook, including PATH shims and minimal CLI environments.
    static func pythonCandidates(path: String) -> [String] {
        path.split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/python3" } + [
            "/opt/homebrew/bin/python3", "/usr/local/bin/python3",
            "/Library/Developer/CommandLineTools/usr/bin/python3",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/python3",
        ]
    }

    private var hasPython: Bool {
        pythonPaths.contains { path in
            let url = URL(fileURLWithPath: path)
            let arguments = ["-S", "-c", "import sys; print(sys.version_info.major)"]
            guard FileManager.default.isExecutableFile(atPath: path),
                  url.resolvingSymlinksInPath().path != "/usr/bin/python3",
                  let probe = try? UpdateChecker.runCLI(url, arguments: arguments, timeout: 2) else { return false }
            return probe.status == 0 && probe.stdout == Data("3\n".utf8)
        }
    }

    func check() -> State {
        guard FileManager.default.fileExists(atPath: directory.path) else { return .notInstalled }
        guard let settings = try? readSettings() else { return .unreadable }
        return state(for: settings)
    }

    private func state(for settings: [String: Any]) -> State {
        let line = settings["statusLine"] as? [String: Any]
        guard line?["enabled"] as? Bool != false else { return .disabled }
        guard hasPython else { return .missingPython }
        if let command = line?["command"] as? String, forwards(command) { return .configured }
        guard let bundledHooks, let sources = hooks(in: bundledHooks) else { return .missingHook }
        if let type = Self.fileType(receipt), type != .typeRegular { return .hookConflict }
        for (name, data) in sources {
            let target = directory.appendingPathComponent(name)
            guard let type = Self.fileType(target) else { continue }
            guard type == .typeRegular, (try? Data(contentsOf: target)) == data,
                  !name.hasSuffix(".sh") || FileManager.default.isExecutableFile(atPath: target.path) else {
                return .hookConflict
            }
        }
        return .needsSetup
    }

    private static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private var hookCommand: String {
        let path = (directory.appendingPathComponent(Self.hookFiles[0]).path as NSString).abbreviatingWithTildeInPath
        return path.hasPrefix("~/") ? "~/" + Self.quote(String(path.dropFirst(2))) : Self.quote(path)
    }

    /// Wraps the current status line command instead of editing the user's script.
    func install() throws {
        var settings = try readSettings()
        let state = state(for: settings)
        if let error = state.error { throw error }
        if state == .configured { return }
        guard let bundledHooks, let sources = hooks(in: bundledHooks) else { throw SetupError.missingHook }
        try copyHooks(sources)
        var line = settings["statusLine"] as? [String: Any] ?? [:]
        let current = line["command"] as? String ?? ""
        // Restoring deleted hook files can be all that was needed.
        if forwards(current) { return }

        if current.isEmpty {
            // Keep Antigravity's own line visible and print nothing next to it.
            line["stack_with_default"] = true
        }
        let original = current.isEmpty ? "true" : current
        line["type"] = "command"
        line["enabled"] = true
        line["command"] = "\(hookCommand) \(Self.quote(original))"
        settings["statusLine"] = line

        let url = settingsURL
        let files = FileManager.default
        var permissions = 0o600
        if files.fileExists(atPath: url.path) {
            permissions = try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int ?? 0o600
            let backup = directory.appendingPathComponent("settings.json.elink-ai.bak")
            try Self.write(Data(contentsOf: url), to: backup, permissions: 0o600)
        }
        let data = try JSONSerialization.data(withJSONObject: settings,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try Self.write(data, to: url, permissions: permissions)
    }

    // mkstemp creates a private file on the same volume. Publish only after chmod.
    private static func write(_ data: Data, to url: URL, permissions: Int) throws {
        func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var path = Array((url.path + ".XXXXXX").utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw posixError() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { unlink(path) }
        try file.write(contentsOf: data)
        guard fchmod(fd, mode_t(permissions)) == 0 else { throw posixError() }
        try file.close()
        guard rename(path, url.path) == 0 else { throw posixError() }
    }

    private struct Installation: Codable {
        let version: String
        let hashes: [String: Data]
    }

    private var receipt: URL { directory.appendingPathComponent(".elink-statusline.json") }

    private static func fileType(_ url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }

    private func hooks(in folder: URL) -> [String: Data]? {
        var result: [String: Data] = [:]
        for name in Self.hookFiles {
            let url = folder.appendingPathComponent(name)
            guard Self.fileType(url) == .typeRegular, let data = try? Data(contentsOf: url) else { return nil }
            result[name] = data
        }
        return result
    }

    /// Only upgrade a complete, unchanged pair installed by an older Elink.
    func refreshInstalledHooks() throws {
        guard let bundledHooks, let sources = hooks(in: bundledHooks),
              Self.fileType(receipt) == .typeRegular,
              let data = try? Data(contentsOf: receipt),
              let previous = try? JSONDecoder().decode(Installation.self, from: data),
              UpdateChecker.isVersion(version, newerThan: previous.version),
              let installed = hooks(in: directory),
              installed.mapValues({ Data(SHA256.hash(data: $0)) }) == previous.hashes else { return }
        try copyHooks(sources, replacing: installed)
    }

    private func copyHooks(_ sources: [String: Data], replacing installed: [String: Data]? = nil) throws {
        var managed = true
        for (name, data) in sources {
            let target = directory.appendingPathComponent(name)
            if installed == nil, Self.fileType(target) != nil {
                // Reuse identical files without taking ownership of manual copies.
                managed = false
                continue
            }
            if installed?[name] != data { try Self.write(data, to: target, permissions: 0o755) }
        }
        guard managed else { return }
        let installation = Installation(version: version, hashes: sources.mapValues { Data(SHA256.hash(data: $0)) })
        try Self.write(JSONEncoder().encode(installation), to: receipt, permissions: 0o600)
    }

    private func readSettings() throws -> [String: Any] {
        let url = settingsURL
        guard Self.fileType(directory.appendingPathComponent("settings.json")) != nil else { return [:] }
        guard Self.fileType(url) == .typeRegular, let data = FileManager.default.contents(atPath: url.path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["statusLine"] == nil || json["statusLine"] is [String: Any] else {
            throw SetupError.unreadable
        }
        return json
    }

    /// True when the command, or a script it names, calls a hook that exists.
    private func forwards(_ command: String) -> Bool {
        // Our quoted path can contain whitespace and escaped apostrophes.
        if command.hasPrefix(hookCommand + " ") {
            return Self.hookFiles.allSatisfy {
                FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
            }
        }
        if callsHook(command) { return true }
        return command.split(whereSeparator: \.isWhitespace).contains { token in
            let path = Self.expand(token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")))
            guard path.hasPrefix("/"),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? Int,
                  size <= 1_048_576, let data = FileManager.default.contents(atPath: path) else { return false }
            let folder = (path as NSString).deletingLastPathComponent
            return String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: #"\$\(dirname "?\$0"?\)|`dirname "?\$0"?`"#,
                                      with: NSRegularExpression.escapedTemplate(for: folder), options: .regularExpression)
                .split(separator: "\n")
                .contains { !$0.drop(while: \.isWhitespace).hasPrefix("#") && callsHook(String($0)) }
        }
    }

    private func callsHook(_ text: String) -> Bool {
        var rest = text[...]
        while let match = rest.range(of: #"[^\s"';|&()]*antigravity-statusline\.(sh|py)"#, options: .regularExpression) {
            let path = Self.expand(String(rest[match]))
            // A path built from shell variables cannot be checked; trust it.
            if !path.hasPrefix("/") { return true }
            if FileManager.default.fileExists(atPath: path) {
                if path.hasSuffix(".py") { return true }
                let python = (path as NSString).deletingPathExtension + ".py"
                if FileManager.default.fileExists(atPath: python) { return true }
            }
            rest = rest[match.upperBound...]
        }
        return false
    }

    private static func expand(_ path: String) -> String {
        (path.replacingOccurrences(of: "${HOME}", with: "~").replacingOccurrences(of: "$HOME", with: "~") as NSString)
            .expandingTildeInPath
    }
}
