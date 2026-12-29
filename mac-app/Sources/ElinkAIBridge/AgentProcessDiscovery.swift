import Foundation

// 移植自 agent-notch：通过 ps/lsof 发现终端里运行的 Claude Code / Codex 进程，
// 再扫描 ~/.claude、~/.codex 的 transcript 构建会话树。存活来自操作系统进程
// 状态，绝不来自文件 mtime。

/// Claude Code 为每个进程维护的登记文件 `~/.claude/sessions/<pid>.json`。
/// 这是未公开的内部格式，读不懂就当没有，由 cwd 回退兜底。
struct ClaudeSessionRecord: Equatable {
    let sessionID: String
    let turn: SessionTurn?

    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/sessions")

    static func load(pid: String, root: URL = root) -> Self? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("\(pid).json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["sessionId"] as? String, !id.isEmpty else { return nil }
        let turn: SessionTurn?
        switch object["status"] as? String {
        case "busy": turn = .working
        case "waiting": turn = .needsYou
        case "idle": turn = .idle
        default: turn = nil
        }
        return Self(sessionID: id, turn: turn)
    }
}

final class ProcessDiscovery {
    // Claude Code 写完即关 transcript，lsof 通常看不到打开的 jsonl，
    // 回退到进程 cwd；Codex 持有 rollout 文件的 fd，路径路由始终可用。
    // Gemini CLI 同样写完即关，回退到 cwd；Antigravity（`agy`）既不持有
    // transcript fd，transcript 里也没有结构化的工作目录，只能按进程数判活。
    struct Snapshot {
        let kind: AgentKind
        let transcriptPath: String?
        var cwd: String?
        var antigravity = false
        /// Claude 与 Gemini CLI 的会话身份：一个终端一个会话。它默认会派生一个共用
        /// 终端的 node 子进程，按 pid 算会把同一次启动算成两个。
        var tty = ""
        var claudeRecord: ClaudeSessionRecord?
        var pid: pid_t?
        var grokSessionID: String?
    }

    private let claudeRecord: (String) -> ClaudeSessionRecord?
    private let grokRecords: () -> [GrokSessionRecord]

    init(claudeRecord: @escaping (String) -> ClaudeSessionRecord? = { ClaudeSessionRecord.load(pid: $0) },
         grokRecords: @escaping () -> [GrokSessionRecord] = { GrokSessionRecord.load() }) {
        self.claudeRecord = claudeRecord
        self.grokRecords = grokRecords
    }

    // 高负载下 Process 启动开销可能超过短超时导致所有 agent 误判为死亡，
    // 因此用宽松的预算，且每次 poll 只跑一次批量 lsof。
    private static let psTimeout: TimeInterval = 2.0
    private static let lsofTimeout: TimeInterval = 2.0

    func liveTranscripts() -> [Snapshot] {
        guard let psOut = run("/bin/ps", ["-Ao", "pid=,ppid=,tty=,command="], timeout: Self.psTimeout) else { return [] }
        return snapshots(psOut: psOut, loadChunks: lsofChunks)
    }

    func snapshots(psOut: String, loadChunks: ([String]) -> [String: String]) -> [Snapshot] {
        var candidates: [(pid: String, tty: String, kind: AgentKind, antigravity: Bool)] = []
        var groks: [Int: String] = [:]
        for line in psOut.split(whereSeparator: \.isNewline) {
            let parts = line.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(maxSplits: 3, whereSeparator: \.isWhitespace)
            guard parts.count == 4 else { continue }
            let pid = String(parts[0]), tty = String(parts[2])
            let command = String(parts[3]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard tty != "??", !command.isEmpty else { continue }  // 必须挂在终端上
            if isClaude(command) { candidates.append((pid, tty, .claude, false)) }
            else if isCodex(command) { candidates.append((pid, tty, .codex, false)) }
            else if isAntigravity(command) { candidates.append((pid, tty, .gemini, true)) }
            else if Self.isGemini(command) { candidates.append((pid, tty, .gemini, false)) }
            else if isGrok(command), let pid = Int(pid) { groks[pid] = tty }
        }
        let chunks = loadChunks(candidates.map(\.pid))
        var out: [Snapshot] = []
        var claimed = Set<String>()
        // 两个终端开着同一个会话时，在线状态仍然成立，但说不清该回到哪一个
        var terminals: [String: Set<String>] = [:]
        var geminiByTTY: [String: Snapshot] = [:]
        // 判活可按文件名择一，目录归属必须在择一和去重前排除交叉持有。
        var directories: [String: Set<String>] = [:]
        var ambiguous = Set<String>()
        func record(_ paths: [String], _ cwd: String?) {
            let files = Set(paths)
            if files.count > 1 {
                ambiguous.formUnion(files)
            } else if let path = files.first, let cwd {
                directories[path, default: []].insert(cwd)
            }
        }
        for (pid, tty, kind, antigravity) in candidates {
            guard let lsof = chunks[pid] else { continue }
            let cwd = workingDirectory(from: lsof)
            // Claude 子代理运行在 .claude/worktrees/agent-*/ —— 它们是父会话
            // 的元数据，不是独立会话
            if kind == .claude, let cwd, cwd.contains("/.claude/worktrees/agent-") { continue }
            switch kind {
            case .claude:
                let files = paths(in: lsof, containing: "/.claude/projects/")
                record(files, cwd)
                if let record = claudeRecord(pid) {
                    terminals[record.sessionID, default: []].insert(tty)
                    guard claimed.insert("claude#\(record.sessionID)").inserted else { continue }
                    let path = files.first { $0.hasSuffix("/\(record.sessionID).jsonl") }
                    out.append(Snapshot(kind: kind, transcriptPath: path, cwd: cwd, tty: tty,
                                        claudeRecord: record, pid: pid_t(pid)))
                    continue
                }
                let path = bestClaudeTranscript(in: files, cwd: cwd)
                guard path != nil || cwd != nil else { continue }
                if let path {
                    let id = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                    terminals[id, default: []].insert(tty)
                }
                // claim key：sessionID ?? tty —— 一个终端对应一个会话
                guard claimed.insert("claude:\(path ?? tty)").inserted else { continue }
                out.append(Snapshot(kind: kind, transcriptPath: path, cwd: cwd, tty: tty))
            case .codex:
                let files = paths(in: lsof, containing: "/.codex/sessions/")
                record(files, cwd)
                guard let path = newestTranscript(in: files) else { continue }
                for file in files { terminals[file, default: []].insert(tty) }
                guard claimed.insert("codex:\(path)").inserted else { continue }
                out.append(Snapshot(kind: kind, transcriptPath: path, cwd: cwd, pid: pid_t(pid)))
            case .grok:
                continue // 有登记文件，不靠 lsof，见下
            case .gemini where antigravity:
                guard claimed.insert("agy:\(tty)").inserted else { continue }
                out.append(Snapshot(kind: kind, transcriptPath: nil, cwd: cwd, antigravity: true))
            case .gemini:
                let files = geminiTranscripts(in: lsof)
                record(files, cwd)
                let path = newestTranscript(in: files)
                guard path != nil || cwd != nil else { continue }
                // 同一终端的启动器和子进程合并成一个，有打开的会话文件的优先
                if geminiByTTY[tty]?.transcriptPath != nil { continue }
                geminiByTTY[tty] = Snapshot(kind: kind, transcriptPath: path, cwd: cwd, tty: tty)
            }
        }
        // 同一终端已有登记的会话时，靠 cwd 匹配的是它的启动脚本或子进程
        let registeredTTYs = Set(out.filter { $0.claudeRecord != nil }.map(\.tty))
        out.removeAll {
            $0.kind == .claude && $0.claudeRecord == nil && $0.transcriptPath == nil && registeredTTYs.contains($0.tty)
        }
        out += geminiByTTY.keys.sorted().compactMap { geminiByTTY[$0] }
        for i in out.indices {
            if let key = out[i].claudeRecord?.sessionID ?? out[i].transcriptPath, terminals[key]?.count != 1 {
                out[i].pid = nil
            }
            if let path = out[i].transcriptPath, ambiguous.contains(path) || directories[path]?.count != 1 {
                out[i].cwd = nil
            }
        }
        // 异常退出会留下登记，进程还在才算数
        for record in groks.isEmpty ? [] : grokRecords() {
            guard let tty = groks[record.pid], claimed.insert("grok:\(record.sessionID)").inserted else { continue }
            out.append(Snapshot(kind: .grok, transcriptPath: nil, cwd: record.cwd, tty: tty,
                                pid: pid_t(record.pid), grokSessionID: record.sessionID))
        }
        return out
    }

    /// 所有 pid 一次 lsof；-Fn 输出按 `p<pid>` 标记切分。
    /// -n -P 禁用主机/端口名解析：否则持有网络 socket 的 agent 会让 lsof
    /// 卡在反向 DNS 上超时，整个 poll 误判为全部死亡。
    private func lsofChunks(pids: [String]) -> [String: String] {
        guard !pids.isEmpty,
              let outText = run("/usr/sbin/lsof", ["-n", "-P", "-a", "-p", pids.joined(separator: ","), "-Fn"], timeout: Self.lsofTimeout) else { return [:] }
        var chunks: [String: String] = [:]
        var curPid: String?
        var cur = ""
        for line in outText.split(whereSeparator: \.isNewline) {
            if line.first == "p" {
                if let p = curPid { chunks[p] = cur }
                curPid = String(line.dropFirst())
                cur = ""
            } else {
                cur += line + "\n"
            }
        }
        if let p = curPid { chunks[p] = cur }
        return chunks
    }

    private func isClaude(_ command: String) -> Bool {
        let lowered = command.lowercased()
        if lowered.contains("/.local/bin/claude") { return true }
        guard let first = lowered.split(separator: " ").first.map(String.init) else { return false }
        return first == "claude" || first.hasSuffix("/claude")
    }

    private func isCodex(_ command: String) -> Bool {
        let lowered = command.lowercased()
        guard let first = lowered.split(separator: " ").first.map(String.init) else { return false }
        return first == "codex" || first.hasSuffix("/codex") || lowered.contains("/codex/codex")
    }

    private func isGrok(_ command: String) -> Bool {
        guard let first = command.lowercased().split(separator: " ").first else { return false }
        return first == "grok" || first.hasSuffix("/grok")
    }

    private func isAntigravity(_ command: String) -> Bool {
        guard let first = command.lowercased().split(separator: " ").first else { return false }
        return first == "agy" || first.hasSuffix("/agy")
    }

    static func isGemini(_ command: String) -> Bool {
        let lowered = command.lowercased()
        if lowered.contains("@google/gemini-cli") || lowered.contains("/gemini.js") { return true }
        // 只认可执行文件本身，或 node 直接运行的 gemini 脚本；`vim gemini`
        // 这类恰好带 gemini 参数的进程不算
        let tokens = lowered.split(separator: " ")
        func isGeminiToken(_ token: Substring) -> Bool { token == "gemini" || token.hasSuffix("/gemini") }
        guard let first = tokens.first else { return false }
        if isGeminiToken(first) { return true }
        // node 前面可能有任意启动选项（`node --require x /opt/homebrew/bin/gemini`），
        // 不去解析选项，只要参数里有 gemini 入口就算
        guard first == "node" || first.hasSuffix("/node") else { return false }
        return tokens.dropFirst().contains(where: isGeminiToken)
    }

    private func workingDirectory(from lsof: String) -> String? {
        let lines = lsof.split(whereSeparator: \.isNewline).map(String.init)
        for i in lines.indices where lines[i] == "fcwd" && lines.indices.contains(i + 1) {
            let next = lines[i + 1]
            guard next.first == "n" else { continue }
            let v = String(next.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            if v.hasPrefix("/") { return v }
        }
        return nil
    }

    private func paths(in lsof: String, containing fragment: String) -> [String] {
        lsof.split(whereSeparator: \.isNewline).compactMap {
            guard $0.first == "n" else { return nil }
            let v = String($0.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            return v.contains(fragment) && v.hasSuffix(".jsonl") ? v : nil
        }
    }

    private func bestClaudeTranscript(in all: [String], cwd: String?) -> String? {
        // 一个 claude 进程可能打开多个项目 transcript；优先取编码后
        // 项目目录与进程 cwd 匹配的那个
        if all.count > 1, let cwd {
            let encoded = sanitizedClaudeProjectPath(cwd)
            if let preferred = all.first(where: { $0.contains(encoded) }) { return preferred }
        }
        return all.first
    }

    private func newestTranscript(in files: [String]) -> String? {
        // rollout 文件名内嵌时间戳，名称最大即最新
        files.max {
            URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
                < URL(fileURLWithPath: $1).deletingPathExtension().lastPathComponent
        }
    }

    private func geminiTranscripts(in lsof: String) -> [String] {
        lsof.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            guard line.first == "n" else { return nil }
            let v = String(line.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            guard v.contains("/.gemini/tmp/"), v.contains("/chats/session-"),
                  v.hasSuffix(".json") || v.hasSuffix(".jsonl") else { return nil }
            return v
        }
    }

    /// 超时收割队列：只发信号，永不阻塞，因此一条串行队列足够。
    private static let reaper = DispatchQueue(label: "ai.elink.proc-reaper")

    /// 只在调用方自己的线程上阻塞，绝不把等待派发到全局并发队列。
    ///
    /// 旧实现把 `readDataToEndOfFile` + `waitUntilExit` 派发到
    /// `DispatchQueue.global(qos: .utility)`，超时后只 `terminate()` 就返回，
    /// 不解除那个 block，于是每超时一次就永久漏掉一个池线程。漏满 64 个软上限
    /// 后，Foundation 投递子进程退出通知同样抢不到线程，已经退出的子进程也再
    /// 等不到通知，泄漏变得不可逆，全 app 依赖全局队列的工作随之饿死 —— 表现
    /// 为菜单栏无响应而 HTTP 服务（独占串行队列）仍然正常。
    ///
    /// 超时改由只发 SIGKILL 的 timer source 兜底。SIGKILL 不可被忽略或阻塞，
    /// 子进程必死、管道必然 EOF，因此下面的阻塞读取必然返回。
    func run(_ path: String, _ args: [String], environment: [String: String]? = nil, timeout: TimeInterval) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let environment { p.environment = environment }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }

        // pid 被收割后可能立即复用，届时 SIGKILL 会打到无关进程上。
        // kill 与「已收割」标记都排在 reaper 上，靠串行队列互斥。
        let pid = p.processIdentifier
        let reaped = Reaped()
        let killer = DispatchSource.makeTimerSource(queue: Self.reaper)
        killer.schedule(deadline: .now() + timeout)
        killer.setEventHandler { if !reaped.value { kill(pid, SIGKILL) } }
        killer.resume()

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        Self.reaper.sync { reaped.value = true }
        killer.cancel()

        // 超时被杀时判为失败，与旧实现返回 nil 的语义一致；
        // 正常退出即使退出码非 0 也照用输出（lsof 部分失败时常见）。
        guard p.terminationReason == .exit else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// 仅供 `ProcessDiscovery.run` 在 reaper 队列上串行访问。
private final class Reaped {
    var value = false
}

// MARK: - 会话扫描

extension ProcessDiscovery {
    func historyTerminalActive(_ key: HistoryKey, modifiedAt: Date) -> Bool {
        let now = Date()
        guard let output = run("/bin/ps", ["-Ao", "pid=,tty=,etime=,command="], timeout: Self.psTimeout) else { return true }
        return historyTerminalActive(key, modifiedAt: modifiedAt, psOutput: output, now: now, loadChunks: lsofChunks)
    }

    func historyTerminalActive(_ key: HistoryKey, modifiedAt: Date, psOutput: String, now: Date,
                               loadChunks: ([String]) -> [String: String]) -> Bool {
        let cli = HistoryChatCLI(provider: key.provider)
        let terminals = psOutput.split(whereSeparator: \.isNewline).compactMap { line -> (String, Substring, String)? in
            let fields = line.split(maxSplits: 3, whereSeparator: \.isWhitespace)
            guard fields.count == 4, fields[1] != "??" else { return nil }
            let command = String(fields[3])
            let matches: Bool
            switch cli {
            case .claude: matches = isClaude(command)
            case .codex: matches = isCodex(command)
            case .agy: matches = isAntigravity(command)
            case .grok:
                let first = command.split(separator: " ").first ?? ""
                matches = first == "grok" || first.hasSuffix("/grok")
            }
            return matches ? (String(fields[0]), fields[2], command) : nil
        }
        let identity = key.sessionID.lowercased()
        let servers: [(pid: String, elapsed: Substring)] = cli == .codex ? psOutput.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(maxSplits: 3, whereSeparator: \.isWhitespace)
            guard fields.count == 4, fields[1] == "??" else { return nil }
            let command = fields[3].split(whereSeparator: \.isWhitespace)
            let binary = command.first?.split(separator: "/").last
            return binary == "codex-app-server" || (isCodex(String(fields[3])) && command.contains("app-server"))
                ? (String(fields[0]), fields[2]) : nil
        } : []
        guard !terminals.isEmpty || !servers.isEmpty else { return false }
        let chunks = cli == .claude || cli == .codex ? loadChunks(terminals.map(\.0) + servers.map(\.pid)) : [:]
        let serverSessions = Set(servers.compactMap { chunks[$0.pid] }.flatMap(Self.codexServerSessions))
        // 桌面版等没有终端的程序也由服务进程持有写锁。
        if serverSessions.contains(identity) { return true }
        let hasServerHandles = !servers.isEmpty && servers.allSatisfy { chunks[$0.pid] != nil }
        // 查不到服务进程的句柄时占用状态未知，它启动以来改动过的会话按占用处理。
        for server in servers where chunks[server.pid] == nil {
            if let seconds = Self.elapsedSeconds(server.elapsed), modifiedAt >= now.addingTimeInterval(-seconds) { return true }
        }
        for (pid, elapsed, command) in terminals {
            let known: [String]
            if cli == .claude, let record = claudeRecord(pid) {
                known = [record.sessionID]
            } else if let explicit = Self.historyCommandID(command, cli: cli) {
                known = [explicit]
            } else if let chunk = chunks[pid] {
                let fragment = cli == .claude ? "/.claude/projects/" : "/.codex/"
                known = paths(in: chunk, containing: fragment).compactMap { path in
                    let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                    let id = cli == .codex ? String(name.suffix(36)) : name
                    return UUID(uuidString: id) != nil ? id : nil
                }
            } else {
                known = []
            }
            if known.contains(where: { $0.lowercased() == identity }) { return true }
            // 身份未知时，只把进程启动以来改动过的记录视为可能被它占用。
            if known.isEmpty, !hasServerHandles, let seconds = Self.elapsedSeconds(elapsed),
               modifiedAt >= now.addingTimeInterval(-seconds) { return true }
        }
        return false
    }

    private static func codexServerSessions(_ chunk: String) -> [String] {
        chunk.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.first == "n" else { return nil }
            let path = line.dropFirst()
            let name = URL(fileURLWithPath: String(path)).deletingPathExtension().lastPathComponent
            let id: String
            if path.contains("/.codex/thread-writer-locks/"), path.hasSuffix(".lock") {
                id = name
            } else if path.contains("/.codex/sessions/"), path.hasSuffix(".jsonl"), name.hasPrefix("rollout-") {
                id = String(name.suffix(36))
            } else { return nil }
            return UUID(uuidString: id) == nil ? nil : id.lowercased()
        }
    }

    private static func historyCommandID(_ command: String, cli: HistoryChatCLI) -> String? {
        let flags: [String]
        switch cli {
        case .claude: flags = ["--resume", "-r", "--session-id"]
        case .codex: flags = ["resume"]
        case .agy: flags = ["--resume", "--conversation", "-r"]
        case .grok: flags = ["--resume", "-r"]
        }
        let tokens = command.split(whereSeparator: \.isWhitespace).map(String.init)
        for (index, token) in tokens.enumerated().dropFirst() {
            if flags.contains(token), tokens.indices.contains(index + 1), HistoryChatCLI.validID(tokens[index + 1]) {
                return tokens[index + 1]
            }
            for flag in flags where token.hasPrefix(flag + "=") {
                let id = String(token.dropFirst(flag.count + 1))
                if HistoryChatCLI.validID(id) { return id }
            }
        }
        return nil
    }

    private static func elapsedSeconds(_ value: Substring) -> TimeInterval? {
        let dayAndTime = value.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(dayAndTime.count), let time = dayAndTime.last else { return nil }
        let components = time.split(separator: ":", omittingEmptySubsequences: false)
        let numbers = components.compactMap(Double.init)
        guard (2...3).contains(components.count), numbers.count == components.count,
              let days = dayAndTime.count == 2 ? Double(dayAndTime[0]) : 0 else { return nil }
        return days * 86_400 + numbers.reduce(0) { $0 * 60 + $1 }
    }
}
