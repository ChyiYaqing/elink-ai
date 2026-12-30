import Foundation

/// 用系统自带的 /usr/bin/ssh 连接。
///
/// 密码和私钥模式不读任何 ssh 配置（`-F /dev/null`）：表单已经给全了登录信息，而配置里的
/// `SendEnv *` 会把放在环境变量里的口令发给服务器，`IdentityFile` 会多递几把私钥，
/// `ProxyJump` 的子进程会带着口令去应答跳板机。需要这些配置的服务器用自动模式。
struct SSHConnection: SSHTransport {
    static let outputLimit = 256 * 1024
    /// askpass 不肯作答时写到 stderr 的记号
    static let askpassRefused = "elink-askpass: refused"

    private let ssh: String
    private let knownHosts: String?

    /// 参数只供测试使用：假的 ssh，以及不碰用户 ~/.ssh 的 known_hosts。
    init(ssh: String = "/usr/bin/ssh", knownHosts: String? = nil) {
        self.ssh = ssh
        self.knownHosts = knownHosts
    }

    /// 远端脚本退出码非零时仍交回标准输出，由解析方判断够不够用。取消时返回 `.timedOut`。
    func run(_ script: String, on server: SSHServer, timeout: TimeInterval,
             operation: CancellableOperation?) -> Result<Data, SSHFailure> {
        connect(script, on: server, timeout: timeout, operation: operation)
    }

    /// 用保存的密码或口令登录，把连接留在后台，经 `socket` 给终端用，终端里就不用再输一遍。
    /// 主机密钥的核对与读取状态时相同。最后一个用它的终端关掉一分钟后，ssh 自己断开。
    func share(_ server: SSHServer, at socket: String, timeout: TimeInterval) -> Bool {
        // 终端的语言设置要这条连接也允许才传得过去
        let result = connect("exit 0\n", on: server, timeout: timeout, operation: nil,
                             options: ["ControlMaster=yes", "ControlPath=\(Self.quoted(socket))", "ControlPersist=60",
                                       "SendEnv=LANG LC_*"])
        guard case .success = result else { return false }
        return FileManager.default.fileExists(atPath: socket)
    }

    private func connect(_ script: String, on server: SSHServer, timeout: TimeInterval,
                         operation: CancellableOperation?, options: [String] = []) -> Result<Data, SSHFailure> {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        // 保存过的私钥可能后来被移走，这不是表单填错。
        if server.auth == .key, !SSHServerStore.isReadableFile(server.keyPath) {
            return .failure(.keyUnreadable)
        }
        do {
            let server = try SSHServerStore.validated(server)
            // 只有本人能进的临时目录。里面的脚本不含口令，口令只在 ssh 的环境变量里。
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("elink-ssh-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let input = directory.appendingPathComponent("script")
            let askpass = directory.appendingPathComponent("askpass")
            try Data(script.utf8).write(to: input)
            try Data(Self.askpassScript.utf8).write(to: askpass)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: askpass.path)

            var known = false
            var pinned = false
            var knownHosts = knownHosts
            var config = "/dev/null"
            if server.auth == .automatic {
                config = directory.appendingPathComponent("config").path
                try Data(Self.automaticConfig.utf8).write(to: URL(fileURLWithPath: config))
            } else {
                known = try !knownKeys(server, deadline: deadline, operation: operation).isEmpty
                // 同一个内网地址换了网络可能是别的机器，本机认识的也可能是那一台，
                // 所以有核实过的公钥时只认它，不看 known_hosts
                if server.auth == .password, let keys = server.hostKeys {
                    guard !keys.isEmpty else { return .failure(.hostKeyUnverified) }
                    let file = directory.appendingPathComponent("known_hosts")
                    let lines = keys.split(separator: "\n").map { "\(Self.knownHostsName(server)) \($0)\n" }
                    try Data(lines.joined().utf8).write(to: file)
                    knownHosts = file.path
                    known = true
                    pinned = true
                }
                // ssh 记不下主机密钥也会照常登录，那样每次都算「第一次见」，换了主机也发现不了。
                guard known || Self.canRecord(in: userKnownHosts) else {
                    throw SSHFailure.invalid(tr("无法写入 \(userKnownHosts)，记不住服务器的主机密钥，所以没有连接",
                                                "Cannot write to \(userKnownHosts) to remember the server's host key, so no connection was made"))
                }
            }
            let outcome = try Self.execute(
                ssh, options.flatMap { ["-o", $0] }
                    + Self.arguments(for: server, known: known, knownHosts: knownHosts, pinned: pinned,
                                     config: config),
                environment: Self.environment(for: server, askpass: askpass.path),
                input: input.path, deadline: deadline, operation: operation)
            if let failure = Self.failure(status: outcome.status, stderr: outcome.stderr, auth: server.auth) {
                return .failure(failure)
            }
            return .success(outcome.stdout)
        } catch {
            return .failure(error as? SSHFailure ?? .unreachable)
        }
    }

    // MARK: - 命令行

    /// 等同于不写 `-F`，只多两条。最后的 accept-new 只在用户没设过时生效。BatchMode：命令行上的选项传不到 ProxyJump 的子进程，
    /// 而跳板机问密码时，没有终端的子进程会交一个空密码上去。
    static let automaticConfig = """
    Host *
    BatchMode yes
    Include ~/.ssh/config
    Host *
    Include /etc/ssh/ssh_config
    Host *
    StrictHostKeyChecking accept-new

    """

    static func arguments(for server: SSHServer, known: Bool, knownHosts: String?, pinned: Bool = false,
                          config: String = "/dev/null") -> [String] {
        // VERBOSE 会打印 “Authenticated to”，用来区分登录前后的失败。
        var options = ["LogLevel=VERBOSE"]
        if server.auth != .automatic { options.append("StrictHostKeyChecking=\(known ? "yes" : "accept-new")") }
        if let knownHosts { options.append("UserKnownHostsFile=\(quoted(knownHosts))") }
        if pinned { options.append("GlobalKnownHostsFile=/dev/null") }
        var arguments = ["-T", "-a", "-x", "-F", config]
        switch server.auth {
        case .automatic:
            // 沿用用户的配置，只关掉会让脚本跑不起来、连接赖着不退或顺手开转发的几项。
            // 已有的 ControlMaster 连接照样复用，只是不由我们来开。
            options += ["BatchMode=yes", "ControlMaster=no", "ClearAllForwardings=yes", "RemoteCommand=none",
                        "PermitLocalCommand=no", "SessionType=default", "StdinNull=no",
                        "ForkAfterAuthentication=no"]
        case .password:
            // password 在前：它的提示由本机 ssh 生成，一定认得出来。
            options += ["PreferredAuthentications=password,keyboard-interactive", "PubkeyAuthentication=no",
                        "NumberOfPasswordPrompts=1", "IdentityAgent=none"]
        case .key:
            // 允许问第二次口令：再问就说明第一次填错了，askpass 会在那时中止。
            options += ["PreferredAuthentications=publickey", "IdentitiesOnly=yes", "IdentityAgent=none",
                        "NumberOfPasswordPrompts=2", "IdentityFile=\(quoted(server.keyPath))"]
        }
        arguments += options.flatMap { ["-o", $0] }
        // 自动模式下 22 是没改过的默认值，写出来会盖掉配置里给这台主机设的 Port。
        if server.auth != .automatic || server.port != 22 { arguments += ["-p", String(server.port)] }
        // 登录 shell 可能是 fish 之类，所以只让它启动 sh，脚本本身走标准输入。
        return arguments + ["-l", server.user, "--", server.host, "/bin/sh -s"]
    }

    /// ssh 会对选项里的路径再做一次拆词和 % 展开。
    static func quoted(_ path: String) -> String {
        let escaped = path.replacingOccurrences(of: "\\", with: "\\\\", options: .literal)
            .replacingOccurrences(of: "\"", with: "\\\"", options: .literal)
            .replacingOccurrences(of: "%", with: "%%", options: .literal)
        return "\"\(escaped)\""
    }

    private static func environment(for server: SSHServer, askpass: String) -> [String: String] {
        guard server.auth != .automatic else {
            var environment = ProcessInfo.processInfo.environment
            // 配置里的 ProxyCommand 常用 Homebrew 装的程序，GUI 应用的 PATH 里没有。
            environment["PATH"] = HistoryChatEnvironment.current()["PATH"]
            environment["SSH_ASKPASS"] = nil
            environment["SSH_ASKPASS_REQUIRE"] = "never"
            environment["LC_ALL"] = "C"
            return environment
        }
        return ["PATH": "/usr/bin:/bin", "LC_ALL": "C",
                "SSH_ASKPASS": askpass, "SSH_ASKPASS_REQUIRE": "force",
                "ELINK_SSH_MODE": server.auth.rawValue,
                "ELINK_SSH_TARGET": "\(server.user)@\(server.host)",
                "ELINK_SSH_SECRET": server.auth == .password ? server.password : server.passphrase]
    }

    /// 只对认得的提示作答，而且只答一次。主机密钥确认、验证码、改密码等一律不答，并直接
    /// 结束 ssh：否则它会拿空密码再试一次，在服务器上多记一次登录失败。
    static let askpassScript = """
    #!/bin/sh
    refuse() { echo '\(askpassRefused)' >&2; kill -TERM "$PPID"; exit 1; }
    case "$ELINK_SSH_MODE:$1" in
      "password:$ELINK_SSH_TARGET's password: ") ;;
      "password:($ELINK_SSH_TARGET) "[Pp]assword:*) ;;
      "password:($ELINK_SSH_TARGET) "[Pp]"assword for "*) ;;
      "password:($ELINK_SSH_TARGET) "*"'s password:"*) ;;
      "key:Enter passphrase for key "*) ;;
      *) refuse ;;
    esac
    [ -n "$ELINK_SSH_SECRET" ] || refuse
    /bin/mkdir "${0%/*}/answered" 2>/dev/null || refuse
    printf '%s\\n' "$ELINK_SSH_SECRET"

    """

    // MARK: - 失败原因

    /// `status` 为 -1 表示 ssh 被信号结束。返回 nil 表示脚本已经在远端跑过。
    static func failure(status: Int32, stderr: String, auth: SSHServer.Auth) -> SSHFailure? {
        // ssh 自己出错时用 255，其余都是远端脚本的退出码。
        guard status == 255 || status == -1 else { return nil }
        func has(_ texts: String...) -> Bool { texts.contains { stderr.contains($0) } }
        // 登录以后 stderr 里混着远端脚本的输出，不能再按登录失败去认。
        if let login = stderr.range(of: "Authenticated to ", options: .backwards) {
            // 登录的可能只是跳板机，后面目标又拒绝了；当成别的失败会一直重试下去。
            let rest = stderr[login.upperBound...]
            if rest.contains("Host key verification failed") { return .hostKeyChanged }
            if rest.range(of: #"\S+@\S+: Permission denied \(|: Too many authentication failures"#,
                          options: .regularExpression) != nil { return .authentication }
            return has("closed by remote host", "Broken pipe", "Connection reset", "not responding")
                ? .unreachable : .malformed
        }
        if has("Host key verification failed", "REMOTE HOST IDENTIFICATION HAS CHANGED") { return .hostKeyChanged }
        if auth == .key, has("Load key \"") { return .keyUnreadable }
        if has(askpassRefused) { return auth == .key ? .passphrase : .authentication }
        if has("Permission denied (", "Too many authentication failures") { return .authentication }
        if has("timed out") { return .timedOut }
        return .unreachable
    }

    /// known_hosts 里有没有这台主机。`accept-new` 只比对同一类型的密钥，换一种类型就会被当成
    /// 新主机收下；所以已经认识的主机要改用 `yes`，免得把密码发给冒充者。
    private func knownKeys(_ server: SSHServer, deadline: TimeInterval,
                           operation: CancellableOperation?) throws -> String {
        // 除了用户自己的，ssh 还会看系统的那份，公司的 CA 常配在那里。
        let files = [userKnownHosts, userKnownHosts + "2", "/etc/ssh/ssh_known_hosts", "/etc/ssh/ssh_known_hosts2"]
        for file in files where FileManager.default.fileExists(atPath: file) {
            let found = try Self.execute("/usr/bin/ssh-keygen", ["-F", Self.knownHostsName(server), "-f", file],
                                         environment: ["LC_ALL": "C"], input: "/dev/null",
                                         deadline: deadline, operation: operation)
            if found.status == 0 { return String(decoding: found.stdout, as: UTF8.self) }
        }
        return ""
    }

    private static func knownHostsName(_ server: SSHServer) -> String {
        server.port == 22 ? server.host : "[\(server.host)]:\(server.port)"
    }

    func hostKeys(of server: SSHServer) -> String? {
        let found = try? knownKeys(server, deadline: ProcessInfo.processInfo.systemUptime + 5, operation: nil)
        // 去掉注释、CA 和吊销标记，以及可能加了盐的主机名
        let keys = found?.split(separator: "\n").filter { !$0.hasPrefix("#") && !$0.hasPrefix("@") }
            .map { $0.split(separator: " ").dropFirst().prefix(2).joined(separator: " ") }
            .filter(SSHServerStore.isHostKey)
        return keys.flatMap { $0.isEmpty ? nil : $0.joined(separator: "\n") }
    }

    private var userKnownHosts: String {
        knownHosts ?? FileManager.default.homeDirectoryForCurrentUser.path + "/.ssh/known_hosts"
    }

    /// 文件或 ~/.ssh 还不存在时 ssh 会自己建。
    private static func canRecord(in file: String) -> Bool {
        let directory = (file as NSString).deletingLastPathComponent
        for path in [file, directory] where FileManager.default.fileExists(atPath: path) {
            // ssh 以读写方式打开，只能写不能读也不行
            return FileManager.default.isWritableFile(atPath: path) && FileManager.default.isReadableFile(atPath: path)
        }
        return true
    }

    // MARK: - 子进程

    /// 不用 `Process`：这里要单独的会话，好让 ssh 摸不到终端，并能连同 ProxyCommand 一起结束。
    private static func execute(_ binary: String, _ arguments: [String], environment: [String: String],
                                input: String, deadline: TimeInterval, operation: CancellableOperation?)
        throws -> (status: Int32, stdout: Data, stderr: String) {
        var pipes: [Int32] = [-1, -1, -1, -1]
        defer { pipes.filter { $0 >= 0 }.forEach { close($0) } }
        for index in [0, 2] {
            var pair: [Int32] = [-1, -1]
            guard pipe(&pair) == 0 else { throw SSHFailure.unreachable }
            pipes[index] = pair[0]
            pipes[index + 1] = pair[1]
            pair.forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }
            _ = fcntl(pair[0], F_SETFL, O_NONBLOCK)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, input, O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, pipes[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, pipes[3], STDERR_FILENO)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var signals = sigset_t()
        sigemptyset(&signals)
        posix_spawnattr_setsigmask(&attributes, &signals)
        sigfillset(&signals)
        posix_spawnattr_setsigdefault(&attributes, &signals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                    | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var argv = ([binary] + arguments).map { strdup($0) } + [nil]
        var env = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; env.forEach { free($0) } }
        var child: pid_t = 0
        guard posix_spawn(&child, binary, &actions, &attributes, &argv, &env) == 0 else {
            throw SSHFailure.unreachable
        }
        for index in [1, 3] {
            close(pipes[index])
            pipes[index] = -1
        }

        // 先清理进程组再收割组长，组号就不会在发信号前被别人复用。
        func reap() -> Int32 {
            kill(-child, SIGKILL)
            var status: Int32 = 0
            while waitpid(child, &status, 0) < 0 && errno == EINTR {}
            return status & 0x7f == 0 ? (status >> 8) & 0xff : -1
        }

        var outputs = [Data(), Data()]
        while true {
            // 先看退出再读：退出前写下的内容这时都已经在管道里。也因此不等 EOF，
            // ProxyCommand 之类可能还攥着管道不放。
            var info = siginfo_t()
            let exited = waitid(P_PID, id_t(child), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == child
            var open: [pollfd] = []
            for index in 0...1 where pipes[index * 2] >= 0 {
                if read(pipes[index * 2], into: &outputs[index]) {
                    open.append(pollfd(fd: pipes[index * 2], events: Int16(POLLIN), revents: 0))
                } else {
                    close(pipes[index * 2])
                    pipes[index * 2] = -1
                }
            }
            if outputs.contains(where: { $0.count > outputLimit }) {
                _ = reap()
                throw SSHFailure.malformed
            }
            if exited { break }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 || operation?.isCancelled == true {
                _ = reap()
                throw SSHFailure.timedOut
            }
            // 管道都关了就只差进程退出，等得短一些。
            poll(&open, nfds_t(open.count), Int32(min(remaining * 1000 + 1, open.isEmpty ? 10 : 100)))
        }
        return (reap(), outputs[0], String(decoding: outputs[1], as: UTF8.self))
    }

    /// 读到暂时没有数据或超过上限为止。返回 false 表示对方已经关闭。
    private static func read(_ descriptor: Int32, into data: inout Data) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while data.count <= outputLimit {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return count < 0 && errno == EAGAIN }
            data.append(contentsOf: buffer[0..<count])
        }
        return true
    }
}
