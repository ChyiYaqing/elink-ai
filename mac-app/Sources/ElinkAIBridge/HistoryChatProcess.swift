import Foundation

final class HistoryChatProcess {
    struct Outcome {
        let exit: Int32
        let stderr: String
        let cancelled: Bool
    }

    struct LaunchError: LocalizedError {
        let code: Int32
        var errorDescription: String? { String(cString: strerror(code)) }
    }

    private let lock = NSLock()
    private var pid: pid_t?
    private var cancelled = false
    private var promptFile: URL?

    func run(cli: HistoryChatCLI, binary: String, resume: String?, directory: URL, prompt: String, model: String? = nil,
             event: @escaping (HistoryChatEvent) -> Void) throws -> Outcome {
        let input: FileHandle
        if cli == .grok {
            let temporary = try Self.temporaryFile()
            defer { try? temporary.handle.close() }
            try lock.holding {
                if cancelled {
                    try? FileManager.default.removeItem(at: temporary.url)
                    throw CancellationError()
                }
                promptFile = temporary.url
            }
        }
        defer { lock.holding { deletePromptFile() } }
        if cli == .grok {
            // Grok 只收到临时文件路径，内容在启动前写完。
            try lock.holding {
                guard let promptFile, !cancelled else { throw CancellationError() }
                let writer = try FileHandle(forWritingTo: promptFile)
                defer { try? writer.close() }
                try writer.write(contentsOf: Data(prompt.utf8))
            }
            input = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/null"))
        } else {
            // stdin 使用匿名文件描述符，避免 CLI 提前退出时产生 SIGPIPE。
            let temporary = try Self.temporaryFile()
            try FileManager.default.removeItem(at: temporary.url)
            input = temporary.handle
            try input.write(contentsOf: cli.stdin(prompt))
            try input.seek(toOffset: 0)
        }
        defer { try? input.close() }

        let output = Pipe()
        let errors = Pipe()
        defer {
            try? output.fileHandleForWriting.close()
            try? errors.fileHandleForWriting.close()
        }
        let child = try lock.holding {
            guard !cancelled else { throw CancellationError() }
            let args = cli.arguments(resume: resume, promptFile: promptFile?.path, model: model)
            let child = try Self.spawn(binary, args: args, cwd: directory.path, input: input, output: output, errors: errors)
            pid = child
            return child
        }
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()

        let collectors = DispatchGroup()
        let diagnostics = Diagnostics()
        let ended = Ended()
        DispatchQueue.global(qos: .utility).async(group: collectors) {
            Self.read(output.fileHandleForReading, ended: ended) { line in cli.parse(line).forEach(event) }
        }
        DispatchQueue.global(qos: .utility).async(group: collectors) {
            Self.drain(errors.fileHandleForReading, ended: ended) { chunk in diagnostics.append(chunk) }
        }

        // 先等退出，清理进程组之后才收割组长，避免组号在发信号前被复用。
        var info = siginfo_t()
        while waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT) != 0 && errno == EINTR {}
        let wasCancelled = lock.holding { cancelled }
        if wasCancelled {
            // 组长可能先退出，仍给同组进程处理 SIGINT 的时间。
            let deadline = DispatchTime.now() + .milliseconds(2_600)
            while kill(-child, 0) == 0 && DispatchTime.now() < deadline {
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
        lock.holding {
            if pid == child {
                kill(-child, SIGKILL)
                pid = nil
            }
        }
        var status: Int32 = 0
        while waitpid(child, &status, 0) < 0 {
            if errno != EINTR { status = 1 << 8; break }
        }
        ended.set()
        collectors.wait()
        let signal = status & 0x7f
        return Outcome(exit: signal == 0 ? (status >> 8) & 0xff : 128 + signal,
                       stderr: diagnostics.text, cancelled: wasCancelled)
    }

    func cancel() {
        lock.holding {
            guard !cancelled else { return }
            cancelled = true
            guard let pid else { return }
            kill(-pid, SIGINT)
            escalate(pid, signal: SIGTERM, after: .seconds(2))
            escalate(pid, signal: SIGKILL, after: .milliseconds(2_500))
        }
    }

    func stopImmediately() {
        lock.holding {
            cancelled = true
            if let pid { kill(-pid, SIGKILL) }
            deletePromptFile()
        }
    }

    private func escalate(_ child: pid_t, signal: Int32, after delay: DispatchTimeInterval) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.holding {
                if self.pid == child { kill(-child, signal) }
            }
        }
    }

    private func deletePromptFile() {
        if let promptFile { try? FileManager.default.removeItem(at: promptFile) }
        promptFile = nil
    }

    private static func temporaryFile() throws -> (url: URL, handle: FileHandle) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("elink-chat-XXXXXX")
        var name = Array(base.path.utf8CString)
        let descriptor = mkstemp(&name)
        guard descriptor >= 0 else { throw LaunchError(code: errno) }
        // mkstemp 以 0600 创建；原始 fd 不应由 CLI 或旁路子进程继承。
        if fcntl(descriptor, F_SETFD, FD_CLOEXEC) < 0 {
            let code = errno
            close(descriptor)
            unlink(name)
            throw LaunchError(code: code)
        }
        return (URL(fileURLWithPath: String(cString: name)), FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
    }

    private static func spawn(_ binary: String, args: [String], cwd: String, input: FileHandle,
                              output: Pipe, errors: Pipe) throws -> pid_t {
        func check(_ code: Int32) throws { if code != 0 { throw LaunchError(code: code) } }
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }

        try cwd.withCString {
            if #available(macOS 26, *) { try check(posix_spawn_file_actions_addchdir(&actions, $0)) }
            else { try check(posix_spawn_file_actions_addchdir_np(&actions, $0)) }
        }
        let outputs = [(output, STDOUT_FILENO), (errors, STDERR_FILENO)]
        try check(posix_spawn_file_actions_adddup2(&actions, input.fileDescriptor, STDIN_FILENO))
        // CLOEXEC_DEFAULT 避免后台聊天继承同进程其他轮次的管道。
        for (pipe, target) in outputs {
            try check(posix_spawn_file_actions_adddup2(&actions, pipe.fileHandleForWriting.fileDescriptor, target))
        }
        var signals = sigset_t()
        sigemptyset(&signals)
        sigaddset(&signals, SIGINT)
        sigaddset(&signals, SIGTERM)
        try check(posix_spawnattr_setsigdefault(&attributes, &signals))
        sigemptyset(&signals)
        try check(posix_spawnattr_setsigmask(&attributes, &signals))
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                              | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        var argv = ([binary] + args).map { strdup($0) } + [nil]
        var env = HistoryChatEnvironment.current().map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; env.forEach { free($0) } }
        var child: pid_t = 0
        try check(posix_spawn(&child, binary, &actions, &attributes, &argv, &env))
        return child
    }

    private static func drain(_ handle: FileHandle, ended: Ended, _ receive: (Data) -> Void) {
        defer { try? handle.close() }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            // CLI 留下的常驻进程可能继承管道，永远等不到 EOF。CLI 退出后读空即结束，最多再读两秒。
            var state = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&state, 1, 250)
            if let end = ended.time, ready == 0 || end.duration(to: .now) > .seconds(2) { return }
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            receive(Data(buffer.prefix(count)))
        }
    }

    private static func read(_ handle: FileHandle, ended: Ended, _ receive: (Data) -> Void) {
        var line = Data()
        drain(handle, ended: ended) { chunk in
            var start = chunk.startIndex
            while let newline = chunk[start...].firstIndex(of: 10) {
                line.append(contentsOf: chunk[start..<newline])
                if !line.isEmpty { receive(line) }
                line.removeAll(keepingCapacity: true)
                start = newline + 1
            }
            line.append(contentsOf: chunk[start...])
        }
        if !line.isEmpty { receive(line) }
    }

    private final class Ended {
        private let lock = NSLock()
        private var ended: ContinuousClock.Instant?
        var time: ContinuousClock.Instant? { lock.holding { ended } }
        func set() { lock.holding { ended = .now } }
    }

    private final class Diagnostics {
        private var data = Data()
        var text: String { String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        func append(_ chunk: Data) {
            data.append(chunk)
            if data.count > 65_536 { data.removeFirst(data.count - 65_536) }
        }
    }
}
