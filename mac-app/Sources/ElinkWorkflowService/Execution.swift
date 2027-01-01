import Foundation
import HarnessKit
import WorkflowProtocol

/// 一次派发的取消范围。每个子进程有独立的进程组和超时。
final class Execution {
    private let lock = NSLock()
    private var running: [UUID: ManagedProcess] = [:]
    private var stopped = false
    let deadline: Date

    init(deadline: Date) { self.deadline = deadline }

    func cancel() {
        let processes = lock.withLock { () -> [ManagedProcess] in
            stopped = true
            return Array(running.values)
        }
        for process in processes { process.stopImmediately() }
    }

    func check() throws {
        if lock.withLock({ stopped }) { throw CancellationError() }
        guard Date() < deadline else { throw WorkflowError("已到截止时间") }
    }

    struct Output {
        let code: Int32
        let data: Data
        let diagnostic: String
        var text: String { String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines) }
    }

    func run(_ binary: String, _ args: [String], in directory: URL, environment: [String: String],
             input: Data = Data(), inputStream: FileHandle? = nil, timeout: TimeInterval = 60, limit: Int = 2_000_000,
             promptDirectory: URL? = nil, onChunk: ((Data) -> Void)? = nil,
             watchdog: (() -> Bool)? = nil) throws -> Output {
        try check()
        let id = UUID()
        let process = ManagedProcess()
        try lock.withLock {
            guard !stopped else { throw CancellationError() }
            running[id] = process
        }
        defer { _ = lock.withLock { running.removeValue(forKey: id) } }
        let end = min(deadline, Date().addingTimeInterval(timeout))
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + min(timeout, 1), repeating: 1)
        timer.setEventHandler {
            if Date() >= end || watchdog?() == false { process.stopImmediately() }
        }
        timer.resume()
        defer { timer.cancel() }

        var bytes = Data()
        var length = 0
        let outcome = try process.run(binary: binary, directory: directory, environment: environment, inputData: input,
                                      inputStream: inputStream,
                                      promptFileRequired: promptDirectory != nil,
                                      temporaryDirectory: promptDirectory ?? FileManager.default.temporaryDirectory,
                                      arguments: { file in
            guard let file else { return args }
            return args.map { $0 == Self.promptMarker ? file : $0 }
        }) { chunk in
            length += chunk.count
            guard length <= limit else { process.stopImmediately(); return }
            if let onChunk { onChunk(chunk) } else { bytes.append(chunk) }
        }
        try check()
        guard length <= limit else { throw HarnessFailure.limit }
        guard !outcome.cancelled, Date() < end else { throw WorkflowError("执行超时或长时间未取得进展") }
        guard outcome.drained else { throw HarnessFailure.truncated }
        return Output(code: outcome.exit, data: bytes, diagnostic: outcome.stderr)
    }

    static let promptMarker = "ELINK_PRIVATE_PROMPT_FILE"
}

extension URL {
    // Foundation 会把 /private/var 简写为 /var，系统隔离与 SQLite NOFOLLOW 都需要实际挂载路径。
    var physicalPath: String {
        guard let pointer = realpath(path, nil) else { return path }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    func directory(_ name: String) throws -> URL {
        let url = appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        return url
    }
}

struct Sandbox {
    static let path = "/usr/bin/sandbox-exec"

    // 只把路径作为 -D 数据参数传入。仓库名、分支名和模型产物都不参与规则拼接。
    static func arguments(worktree: URL, home: URL, binary: String, role: HarnessRole?,
                          login: CLILogin? = nil, paths: [String] = []) -> [String] {
        var parameters: [String] = []
        let tree = worktree.physicalPath
        var profile = """
        (version 1)
        (deny default)
        (import "system.sb")
        (allow sysctl-read process-exec process-fork)
        (allow file-read-metadata (path-ancestors (param "TREE")) (path-ancestors (param "HOME"))
            (path-ancestors (param "BINARY")) (path-ancestors "/Applications/Xcode.app"))
        (allow file-read* file-map-executable (literal (param "BINARY"))
            (subpath "/bin") (subpath "/usr/bin")
            (subpath "/Library/Developer") (subpath "/Applications/Xcode.app")
            (subpath "/opt/homebrew/Cellar") (subpath "/opt/homebrew/lib")
            (subpath "/opt/homebrew/opt") (subpath "/opt/homebrew/bin")
            (subpath "/usr/local/Cellar") (subpath "/usr/local/lib")
            (subpath "/usr/local/opt") (subpath "/usr/local/bin")
            (subpath (param "TREE")) (subpath (param "HOME")))
        (allow file-write* (subpath (param "HOME")))
        """
        if role == nil || (role == .implement && paths.contains(".")) {
            profile += "\n(allow file-write* (subpath (param \"TREE\")))"
        } else if role == .implement {
            for (index, path) in paths.enumerated() where GitWorkspace.allowedPath(path) {
                let key = "PATH_\(index)"
                parameters += ["-D", key + "=" + tree + "/" + path]
                profile += "\n(allow file-write* (subpath (param \"\(key)\")))"
            }
        }
        if role == nil, binary.hasPrefix("/Applications/Xcode.app/"), binary.hasSuffix("/swift") {
            // SwiftPM 发现 XCTest 前，xcrun 需核对本机 Xcode 的许可状态。
            profile += "\n(allow file-read* (literal \"/Library/Preferences/com.apple.dt.Xcode.plist\"))"
        }
        profile += """

        (deny file-write* (literal (param "TREE")) (subpath (param "GIT")))
        (deny file-read* (subpath (param "GIT")))
        (deny network*)
        """
        if role != nil {
            profile += """

            (allow network-outbound (remote tcp "*:443"))
            (allow mach-lookup (global-name "com.apple.dnssd.service") (global-name "com.apple.trustd.agent"))
            """
            switch login {
            case .keychain:
                profile += """

                (allow mach-lookup (global-name "com.apple.securityd") (global-name "com.apple.SecurityServer")
                    (global-name "com.apple.securityd.xpc"))
                """
            case let .file(url):
                parameters += ["-D", "LOGIN=" + url.path]
                profile += """

                (allow file-read-metadata (path-ancestors (param "LOGIN")))
                (allow file-read* (literal (param "LOGIN")))
                (deny file-write* (literal (param "LOGIN")))
                """
            case nil: break
            }
        }
        return parameters + ["-D", "TREE=" + tree, "-D", "GIT=" + tree + "/.git",
                "-D", "HOME=" + home.physicalPath, "-D", "BINARY=" + URL(fileURLWithPath: binary).physicalPath,
                "-p", profile, binary]
    }

    static func environment(home: URL) -> [String: String] {
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
         "HOME": home.path, "CFFIXED_USER_HOME": home.path, "TMPDIR": home.path + "/",
         "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8", "CI": "true",
         "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
         "PYTHONDONTWRITEBYTECODE": "1", "PYTEST_DISABLE_PLUGIN_AUTOLOAD": "1"]
    }
}
