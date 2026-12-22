import AppKit
import Darwin

/// 从会话进程找到它所在的终端并切过去。
///
/// 直接开在终端里的会话，沿父进程就能找到终端应用。跑在 herdr 里的会话是常驻服务的
/// 子进程，追不到窗口，改用它给每个面板设置的环境变量定位面板，再激活 herdr 客户端
/// 所在的终端。不按会话 ID 找面板：/clear 或压缩之后 herdr 记的 ID 会过期。
enum SessionTerminal {
    struct HerdrPane: Equatable {
        let id: String
        let socket: String

        init?(environment: [String: String]) {
            guard let id = environment["HERDR_PANE_ID"], !id.isEmpty, !id.hasPrefix("-"),
                  let socket = environment["HERDR_SOCKET_PATH"], !socket.isEmpty else { return nil }
            self.id = id
            self.socket = socket
        }
    }

    /// 完成回调在主线程，false 表示没能切过去。不在 herdr 里的会话只能切到终端应用，
    /// 选中具体标签页需要另外的自动化授权。
    static func show(pid: pid_t, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var app: NSRunningApplication?
            if let pane = HerdrPane(environment: environment(of: pid)) {
                let list = ProcessDiscovery().run("/bin/ps", ["-Ao", "pid=,tty=,command="], timeout: 2) ?? ""
                for client in herdrClients(in: list, socket: pane.socket) {
                    guard let host = hostApplication(of: client), let herdr = executable(of: client) else { continue }
                    if focus(pane, using: herdr) { app = host }
                    break
                }
            } else {
                app = hostApplication(of: pid)
            }
            DispatchQueue.main.async {
                completion(app?.activate(options: [.activateIgnoringOtherApps]) ?? false)
            }
        }
    }

    /// 挂在终端上、连着同一个服务的 herdr 界面进程；`--remote` 连的是别的机器，不算。
    /// 命名会话的 socket 在 `sessions/<名字>/` 下，默认会话直接在配置目录里。
    static func herdrClients(in ps: String, socket: String) -> [pid_t] {
        let directory = URL(fileURLWithPath: socket).deletingLastPathComponent()
        let target = directory.deletingLastPathComponent().lastPathComponent == "sessions"
            ? directory.lastPathComponent : "default"
        return ps.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard parts.count == 3, parts[1] != "??" else { return nil }
            let command = parts[2].split(whereSeparator: \.isWhitespace)
            guard command.first?.split(separator: "/").last == "herdr", !command.contains("--remote") else { return nil }
            var name = "default"
            if let flag = command.firstIndex(of: "--session"), flag + 1 < command.count {
                name = String(command[flag + 1])
            } else if command.count > 3, command[1] == "session", command[2] == "attach" {
                name = String(command[3])
            }
            return name == target ? pid_t(parts[0]) : nil
        }
    }

    /// `KERN_PROCARGS2` 的布局：argc、可执行文件路径、若干 NUL、argc 个参数、环境变量。
    static func parseEnvironment(_ data: Data) -> [String: String] {
        guard data.count > 4 else { return [:] }
        let argc = Int(data.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var rest = data.dropFirst(4)
        rest = rest.drop { $0 != 0 }.drop { $0 == 0 }
        var result: [String: String] = [:]
        for field in rest.split(separator: 0, omittingEmptySubsequences: false).dropFirst(max(0, argc)) {
            if field.isEmpty { break }
            let pair = String(decoding: field, as: UTF8.self).split(separator: "=", maxSplits: 1,
                                                                    omittingEmptySubsequences: false)
            if pair.count == 2 { result[String(pair[0])] = String(pair[1]) }
        }
        return result
    }

    private static func environment(of pid: pid_t) -> [String: String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        var data = Data(count: size)
        let status = data.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
        return status == 0 ? parseEnvironment(data.prefix(size)) : [:]
    }

    private static func parent(of pid: pid_t) -> pid_t? {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    private static func hostApplication(of pid: pid_t) -> NSRunningApplication? {
        var current = pid
        for _ in 0..<16 where current > 1 {
            if let app = NSRunningApplication(processIdentifier: current), app.activationPolicy == .regular { return app }
            guard let next = parent(of: current) else { return nil }
            current = next
        }
        return nil
    }

    private static func executable(of pid: pid_t) -> URL? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? URL(fileURLWithPath: String(cString: buffer)) : nil
    }

    private static func focus(_ pane: HerdrPane, using herdr: URL) -> Bool {
        // 面板移到别的工作区后会换 ID，进程环境里还是旧的；`pane get` 认得旧 ID
        guard let output = run(herdr, ["pane", "get", pane.id], socket: pane.socket),
              let id = paneID(in: output) else { return false }
        return run(herdr, ["agent", "focus", id], socket: pane.socket) != nil
    }

    static func paneID(in output: Data) -> String? {
        let json = try? JSONSerialization.jsonObject(with: output) as? [String: Any]
        let pane = (json?["result"] as? [String: Any])?["pane"] as? [String: Any]
        return pane?["pane_id"] as? String
    }

    private static func run(_ herdr: URL, _ arguments: [String], socket: String) -> Data? {
        let process = Process()
        process.executableURL = herdr
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["HERDR_SOCKET_PATH": socket]) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        guard (try? process.run()) != nil else { return nil }
        guard done.wait(timeout: .now() + 3) == .success else {
            process.terminate()
            return nil
        }
        return process.terminationStatus == 0 ? pipe.fileHandleForReading.readDataToEndOfFile() : nil
    }
}
