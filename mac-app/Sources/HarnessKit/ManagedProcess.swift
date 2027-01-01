import Foundation

/// 每次调用持有自己的进程组。环境、参数和输出解释由调用方决定。
package final class ManagedProcess {
    package init() {}

    package struct Outcome {
        package let drained: Bool
        package let exit: Int32
        package let stderr: String
        package let cancelled: Bool
    }

    struct LaunchError: LocalizedError {
        let code: Int32
        var errorDescription: String? { String(cString: strerror(code)) }
    }

    private let lock = NSLock()
    private var pid: pid_t?
    private var cancelled = false
    private var promptFile: URL?

    package func run(binary: String, directory: URL, environment: [String: String], inputData: Data = Data(),
                     inputStream: FileHandle? = nil,
                     promptFileRequired: Bool = false, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                     arguments: (String?) -> [String], outputChunk: @escaping (Data) -> Void) throws -> Outcome {
        let input: FileHandle
        defer { lock.withLock { deletePromptFile() } }
        if let inputStream {
            input = inputStream
        } else {
            let temporary = try Self.temporaryFile(in: temporaryDirectory)
            if promptFileRequired {
                try lock.withLock {
                    promptFile = temporary.url
                    guard !cancelled else { throw CancellationError() }
                    try temporary.handle.write(contentsOf: inputData)
                    try temporary.handle.close()
                }
                input = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/null"))
            } else {
                // 匿名文件避免 CLI 提前退出时写入管道产生 SIGPIPE。
                try FileManager.default.removeItem(at: temporary.url)
                input = temporary.handle
                try input.write(contentsOf: inputData)
                try input.seek(toOffset: 0)
            }
        }
        defer { try? input.close() }

        let output = Pipe()
        let errors = Pipe()
        defer {
            try? output.fileHandleForWriting.close()
            try? errors.fileHandleForWriting.close()
        }
        let child = try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            let args = arguments(promptFile?.path)
            let child = try Self.spawn(binary, args: args, cwd: directory.path, environment: environment,
                                       input: input, output: output, errors: errors)
            pid = child
            return child
        }
        // 子进程拥有独立的 stdin。父进程持有读端会让已退出对端的管道写入永久等待。
        try? input.close()
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()

        let collectors = DispatchGroup()
        let diagnostics = Diagnostics()
        let ended = Ended()
        DispatchQueue.global(qos: .utility).async(group: collectors) {
            Self.drain(output.fileHandleForReading, ended: ended, outputChunk)
        }
        DispatchQueue.global(qos: .utility).async(group: collectors) {
            Self.drain(errors.fileHandleForReading, ended: ended) { chunk in diagnostics.append(chunk) }
        }

        // 先等退出，清理进程组之后才收割组长，避免组号在发信号前被复用。
        var info = siginfo_t()
        while waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT) != 0 && errno == EINTR {}
        let wasCancelled = lock.withLock { cancelled }
        if wasCancelled {
            // 组长可能先退出，仍给同组进程处理 SIGINT 的时间。
            let deadline = DispatchTime.now() + .milliseconds(2_600)
            while kill(-child, 0) == 0 && DispatchTime.now() < deadline {
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
        lock.withLock {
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
        return Outcome(drained: ended.drained, exit: signal == 0 ? (status >> 8) & 0xff : 128 + signal,
                       stderr: diagnostics.text, cancelled: wasCancelled)
    }

    package func cancel() {
        lock.withLock {
            guard !cancelled else { return }
            cancelled = true
            guard let pid else { return }
            kill(-pid, SIGINT)
            escalate(pid, signal: SIGTERM, after: .seconds(2))
            escalate(pid, signal: SIGKILL, after: .milliseconds(2_500))
        }
    }

    package func stopImmediately() {
        lock.withLock {
            cancelled = true
            if let pid { kill(-pid, SIGKILL) }
            deletePromptFile()
        }
    }

    private func escalate(_ child: pid_t, signal: Int32, after delay: DispatchTimeInterval) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                if self.pid == child { kill(-child, signal) }
            }
        }
    }

    private func deletePromptFile() {
        if let promptFile { try? FileManager.default.removeItem(at: promptFile) }
        promptFile = nil
    }

    private static func temporaryFile(in directory: URL) throws -> (url: URL, handle: FileHandle) {
        let base = directory.appendingPathComponent("elink-input-XXXXXX")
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

    private static func spawn(_ binary: String, args: [String], cwd: String, environment: [String: String],
                              input: FileHandle,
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
        var env = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; env.forEach { free($0) } }
        var child: pid_t = 0
        try check(posix_spawn(&child, binary, &actions, &attributes, &argv, &env))
        return child
    }

    private static func drain(_ handle: FileHandle, ended: Ended, _ receive: (Data) -> Void) {
        defer { try? handle.close() }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            // poll 超时不等于 EOF。退出后最多再等两秒，避免常驻子进程持有管道。
            var state = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&state, 1, 250)
            if let end = ended.time, end.duration(to: .now) > .seconds(2) {
                ended.incomplete()
                return
            }
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { ended.incomplete(); return }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            if count < 0 { ended.incomplete() }
            guard count > 0 else { return }
            receive(Data(buffer.prefix(count)))
        }
    }

    private final class Ended {
        private let lock = NSLock()
        private var complete = true
        var drained: Bool { lock.withLock { complete } }
        func incomplete() { lock.withLock { complete = false } }
        private var ended: ContinuousClock.Instant?
        var time: ContinuousClock.Instant? { lock.withLock { ended } }
        func set() { lock.withLock { ended = .now } }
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
