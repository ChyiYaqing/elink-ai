import Combine
import Foundation

struct HistoryScanResult {
    fileprivate(set) var writes = 0
    fileprivate(set) var skippedCompressedCodex = 0
    fileprivate(set) var failedSources = 0
}

final class HistoryScanner {
    let archive: HistoryArchive
    private let scans = CurrentValueSubject<HistoryScanResult?, Never>(nil)
    var scanResults: AnyPublisher<HistoryScanResult?, Never> { scans.eraseToAnyPublisher() }
    private let home: URL
    private let nodeID: String
    private let queue = DispatchQueue(label: "elink.history-scan", qos: .background)
    private var timer: DispatchSourceTimer?
    private var scanRequested = false
    private var nextRequestedScan = ContinuousClock.now
    private var liveInterval = Duration.seconds(10)
    private var cloudChanges: AnyCancellable?
    private var codexIndex: CodexIndex?
    private var attemptedContinuations: [HistoryKey: HistoryOrigin] = [:]
    private let fm = FileManager.default

    init(archive: HistoryArchive, home: URL, nodeID: String) {
        self.archive = archive
        self.home = home
        self.nodeID = nodeID
        cloudChanges = NotificationCenter.default.publisher(for: HistorySync.didChange, object: archive.store)
            .sink { [weak self] _ in self?.announceChatArchive() }
    }

    deinit { timer?.cancel() }

    func start(interval: TimeInterval = 300, liveInterval: Duration = .seconds(10)) {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            self.liveInterval = liveInterval
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: interval, leeway: .seconds(15))
            timer.setEventHandler { [weak self] in self?.runScan() }
            self.timer = timer
            timer.resume()
        }
    }

    /// 会话有新内容时提前扫描，不等下一轮定时扫描。
    func scanSoon() {
        queue.async { [weak self] in
            guard let self, self.timer != nil, !self.scanRequested else { return }
            self.scanRequested = true
            let wait = max(.seconds(2), ContinuousClock.now.duration(to: self.nextRequestedScan))
            self.queue.asyncAfter(deadline: .now() + .milliseconds(Int(wait / .milliseconds(1)))) { [weak self] in
                self?.scanRequested = false
                self?.runScan()
            }
        }
    }

    private func runScan() {
        let start = ContinuousClock.now
        do {
            let result = try scanOnQueue()
            scans.send(result)
            if result.failedSources > 0 {
                Log.warning("history scan will retry \(result.failedSources) sources", category: "storage")
            }
        } catch {
            scans.send(HistoryScanResult(failedSources: 1))
            Log.warning("history scan failed", category: "storage")
        }
        // 日志很大、扫描很慢时按耗时拉长间隔，最多占用一个核心的 5%。
        let end = ContinuousClock.now
        nextRequestedScan = end + max(liveInterval, start.duration(to: end) * 20)
    }

    func scan() throws -> HistoryScanResult {
        try queue.sync {
            let result = try scanOnQueue()
            scans.send(result)
            return result
        }
    }

    private func scanOnQueue() throws -> HistoryScanResult {
        try archive.read { db in
            let sources = try HistoryArchive.sources(db)
            let origins = try HistoryArchive.continuations(db, nodeID: nodeID)
            let pending = try origins.filter { key, origin in
                guard attemptedContinuations[key] != origin else { return false }
                return try HistoryArchive.existingSession(db, for: key)?.continuedFrom != origin
            }
            var round = Round(archive: archive, db: db, nodeID: nodeID, sources: sources,
                              origins: origins, pending: Set(pending.keys))
            scanTranscripts(&round)
            do {
                try scanCodex(&round)
            } catch {
                round.result.failedSources += 1
            }
            if round.result.failedSources == 0 && !round.retry {
                attemptedContinuations = origins
            }
            return round.result
        }
    }

    private func scanTranscripts(_ round: inout Round) {
        for project in children(home.appendingPathComponent(".claude/projects")) {
            for file in children(project) where file.pathExtension == "jsonl" {
                round.read(file, provider: .claude, id: file.deletingPathExtension().lastPathComponent) { origin in
                    try HistoryExtractors.claude(file, origin: origin)
                }
            }
        }

        for conversation in children(home.appendingPathComponent(".gemini/antigravity-cli/brain")) {
            let logs = conversation.appendingPathComponent(".system_generated/logs")
            let full = logs.appendingPathComponent("transcript_full.jsonl")
            let hasFull = HistorySource.read(full) != nil
            // 完整归档已经写入时，旧的截断版不能覆盖它。
            if !hasFull, round.sources[full.path] != nil { continue }
            let file = hasFull ? full : logs.appendingPathComponent("transcript.jsonl")
            let id = conversation.lastPathComponent
            let workspace = AntigravityWorkspace.database(for: file)
            round.read(file, provider: .antigravity, id: id, dependencies: sqliteFiles(workspace)) { origin in
                try HistoryExtractors.antigravity(file, id: id, origin: origin)
            }
        }

        for project in children(home.appendingPathComponent(".gemini/tmp")) {
            let projectFile = project.appendingPathComponent(".project_root")
            let version = HistorySource.read(projectFile)
            let chats = children(project.appendingPathComponent("chats")).filter { ["json", "jsonl"].contains($0.pathExtension) }
            var stable = true
            for file in chats {
                let read = round.read(file, provider: .gemini, dependencies: [projectFile], sharedDependency: true) { origin in
                    try HistoryExtractors.gemini(file, projectFile: projectFile, origin: origin)
                }
                stable = stable && read
            }
            // 项目文件供多份会话共用，所有会话都处理完才能记下这个版本。
            if stable, !chats.isEmpty, let version, HistorySource.read(projectFile) == version {
                do { try round.checkpoint([projectFile.path: version]) }
                catch { round.result.failedSources += 1 }
            }
        }

        let transcripts = grokTranscripts()
        for file in transcripts {
            let id = file.deletingPathExtension().lastPathComponent
            let session = grokHostSession(id)
            let names = ["meta.json", "grok-session-model"].map(session.appendingPathComponent)
            round.read(file, provider: .grok, id: id, dependencies: names) { [key = round.key(.grok, id), round] origin in
                // 脚本用 -p 新建的会话不是真人对话，在 elink 里继续过的除外。
                if HistorySource.read(session.appendingPathComponent("grok-headless")) != nil, origin(id) == nil,
                   try HistoryArchive.existingSession(round.db, for: key) == nil { return nil }
                return try HistoryExtractors.grokHost(file, session: session, origin: origin)
            }
        }
        // 用新版续聊过的旧会话已迁走，旧文件不再更新。新日志归档过就不能退回旧文件。
        let archived = round.sources.keys.filter { $0.contains("/agent-transcripts/") }.map { URL(fileURLWithPath: $0) }
        let moved = Set((transcripts + archived).map { $0.deletingPathExtension().lastPathComponent })
        for project in children(home.appendingPathComponent(".grok/sessions")) {
            for session in children(project) where !moved.contains(session.lastPathComponent) {
                let file = session.appendingPathComponent("chat_history.jsonl")
                let summary = session.appendingPathComponent("summary.json")
                round.read(file, provider: .grok, id: session.lastPathComponent, dependencies: [summary, session.appendingPathComponent("updates.jsonl")]) { origin in
                    try HistoryExtractors.grok(file, summary: summary, origin: origin)
                }
            }
        }
    }

    private struct CodexIndex {
        let versions: [String: HistorySource]
        let continuations: Set<String>
        let threads: [HistoryCodex.Thread]
        let covered: Set<String>
    }

    private func scanCodex(_ round: inout Round) throws {
        let root = home.appendingPathComponent(".codex")
        let state = root.appendingPathComponent("state_5.sqlite")
        let history = root.appendingPathComponent("thread_history_1.sqlite")
        let databaseFiles = sqliteFiles(state) + sqliteFiles(history)
        let versions = Self.versions(databaseFiles)
        let changed = databaseFiles.contains { versions[$0.path] != round.sources[$0.path] }
        let continuations = Set(round.origins.keys.filter { $0.provider == .codex }.map(\.sessionID))
        let pending = Set(round.pending.filter { $0.provider == .codex }.map(\.sessionID))
        let index: CodexIndex
        if let cached = codexIndex, cached.versions == versions, cached.continuations == continuations,
           !changed, pending.isEmpty {
            index = cached
        } else {
            let threads = versions[state.path] == nil ? [] : try HistoryCodex.threads(state)
            let humans = threads.filter { $0.human || continuations.contains($0.id) }
            let extract = changed ? Set(humans.map(\.id)) : pending
            let projection = versions[history.path] == nil ? HistoryCodex.Projection(covered: [], drafts: [])
                : try HistoryCodex.project(history, threads: humans, extract: extract,
                                           origin: round.originLookup(.codex))
            let modified = versions[history.path]?.date ?? versions[state.path]?.date ?? Date()
            for draft in projection.drafts {
                try round.save(draft, provider: .codex, modified: modified, mayLag: true)
            }
            if versions == Self.versions(databaseFiles) {
                let removed = databaseFiles.map(\.path).filter { versions[$0] == nil && round.sources[$0] != nil }
                try round.checkpoint(versions, removing: removed)
            } else {
                round.retry = true
            }
            index = CodexIndex(versions: versions, continuations: continuations, threads: threads,
                               covered: projection.covered)
            codexIndex = index
        }

        let humans = index.threads.filter { $0.human || continuations.contains($0.id) }
        let rollouts = codexRollouts(root)
        let byID = Dictionary(grouping: rollouts.compactMap { file -> (String, URL)? in
            Self.rolloutID(file).map { ($0, file) }
        }, by: { $0.0 })
        var knownPaths = Set<String>()
        let knownIDs = Set(index.threads.map { $0.id.lowercased() })
        for thread in index.threads {
            if let file = Self.rolloutURL(thread.rollout, in: root) { knownPaths.insert(file.path) }
        }
        for thread in humans where !index.covered.contains(thread.id) {
            var candidates = byID[thread.id.lowercased()]?.map(\.1) ?? []
            if let file = Self.rolloutURL(thread.rollout, in: root) {
                let raw = file.pathExtension == "zst" ? file.deletingPathExtension() : file
                candidates.insert(raw, at: 0)
                candidates.append(raw.appendingPathExtension("zst"))
            }
            if let file = candidates.first(where: { $0.pathExtension == "jsonl" && HistorySource.read($0) != nil }) {
                round.read(file, provider: .codex, id: thread.id) { origin in
                    try HistoryCodex.rollout(file, thread: thread, origin: origin)
                }
            } else if candidates.contains(where: { $0.pathExtension == "zst" && HistorySource.read($0) != nil }),
                      try HistoryArchive.existingSession(round.db, for: round.key(.codex, thread.id)) == nil {
                round.result.skippedCompressedCodex += 1
            }
        }
        for file in rollouts where file.pathExtension == "jsonl" && !knownPaths.contains(file.standardizedFileURL.path) {
            let id = Self.rolloutID(file)
            if let id, knownIDs.contains(id) { continue }
            round.read(file, provider: .codex, id: id) { origin in
                let draft = try HistoryCodex.rollout(file, thread: nil, origin: origin)
                return draft.flatMap { knownIDs.contains($0.id.lowercased()) ? nil : $0 }
            }
        }
    }

    private static func rolloutURL(_ path: String?, in root: URL) -> URL? {
        guard let path, path.hasPrefix("/") else { return nil }
        let file = URL(fileURLWithPath: path).standardizedFileURL
        return file.path.hasPrefix(root.path + "/") ? file : nil
    }

    private static func rolloutID(_ file: URL) -> String? {
        let file = file.pathExtension == "zst" ? file.deletingPathExtension() : file
        let suffix = String(file.deletingPathExtension().lastPathComponent.suffix(36))
        return UUID(uuidString: suffix)?.uuidString.lowercased()
    }

    private func codexRollouts(_ root: URL) -> [URL] {
        var files: [URL] = []
        for name in ["sessions", "archived_sessions"] {
            guard let walker = fm.enumerator(at: root.appendingPathComponent(name),
                                             includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for case let file as URL in walker where file.lastPathComponent.hasPrefix("rollout-") {
                if file.pathExtension == "jsonl" || file.lastPathComponent.hasSuffix(".jsonl.zst") {
                    files.append(file)
                }
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    private func children(_ directory: URL) -> [URL] {
        ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                     options: [.skipsHiddenFiles])) ?? []).sorted { $0.path < $1.path }
    }

    private func grokTranscripts() -> [URL] {
        children(home.appendingPathComponent(".grok/agent-host/projects")).flatMap { project in
            // 子代理的日志在各会话的 subagents 目录里，不会被列出。
            children(project.appendingPathComponent("agent-transcripts")).map {
                $0.appendingPathComponent($0.lastPathComponent + ".jsonl")
            }
        }.filter { HistorySource.read($0) != nil }
    }

    private func grokHostSession(_ id: String) -> URL {
        home.appendingPathComponent(".grok/agent-host/sessions/\(id)")
    }

    private func sqliteFiles(_ file: URL) -> [URL] {
        [file, URL(fileURLWithPath: file.path + "-wal")]
    }

    private static func versions(_ files: [URL]) -> [String: HistorySource] {
        Dictionary(uniqueKeysWithValues: files.compactMap { file in HistorySource.read(file).map { (file.path, $0) } })
    }

    private struct Round {
        let archive: HistoryArchive
        let db: OpaquePointer
        let nodeID: String
        var sources: [String: HistorySource]
        let origins: [HistoryKey: HistoryOrigin]
        let pending: Set<HistoryKey>
        var result = HistoryScanResult()
        var retry = false

        func key(_ provider: HistoryProvider, _ id: String) -> HistoryKey {
            HistoryKey(nodeID: nodeID, provider: provider, sessionID: id)
        }

        func originLookup(_ provider: HistoryProvider) -> HistoryExtractors.OriginLookup {
            let origins = origins
            let nodeID = nodeID
            return { origins[HistoryKey(nodeID: nodeID, provider: provider, sessionID: $0)] }
        }

        @discardableResult
        mutating func read(_ file: URL, provider: HistoryProvider, id: String? = nil, dependencies: [URL] = [],
                           sharedDependency: Bool = false,
                           parse: (HistoryExtractors.OriginLookup) throws -> HistoryDraft?) -> Bool {
            let files = [file] + dependencies
            let versions = HistoryScanner.versions(files)
            guard let source = versions[file.path] else { return false }
            var changed = versions.filter { sources[$0.key] != $0.value }
            let forced = id.map { pending.contains(key(provider, $0)) }
                ?? pending.contains { $0.provider == provider }
            guard !changed.isEmpty || forced else { return true }
            if sharedDependency { changed = changed.filter { $0.key == file.path } }
            do {
                var draft = try parse(originLookup(provider))
                guard versions == HistoryScanner.versions(files) else {
                    retry = true
                    return false
                }
                // Gemini 的 .jsonl 只追加，撤回也是追加一条记录，变短只能是文件残缺。
                if provider == .gemini, file.pathExtension == "jsonl", let old = sources[file.path], source.size < old.size {
                    draft?.isDamaged = true
                }
                if let draft {
                    try save(draft, provider: provider, modified: source.date, changed: changed)
                } else {
                    try checkpoint(changed)
                }
                return true
            } catch {
                result.failedSources += 1
                return false
            }
        }

        mutating func save(_ draft: HistoryDraft, provider: HistoryProvider, modified: Date,
                           changed: [String: HistorySource] = [:], mayLag: Bool = false) throws {
            let key = key(provider, draft.id)
            let origin = origins[key]
            let previous = try HistoryArchive.existing(db, for: key)
            func same(_ a: HistoryMessage, _ b: HistoryMessage) -> Bool { a.role == b.role && a.text == b.text }
            // 残缺的日志只能在归档后面续写。不记指纹，下次仍与上次完整的版本比较。
            if draft.isDamaged, let archived = previous?.messages, !draft.messages.starts(with: archived, by: same) { return }
            // Codex 投影可能还没追上已归档的 rollout。正文只是前缀时保留较长的归档。
            if mayLag, let archived = previous?.messages, archived.count > draft.messages.count,
               archived.starts(with: draft.messages, by: same) {
                return try checkpoint(changed)
            }
            var conversation = draft.conversation(key: key, origin: origin, modified: modified)
            var remove: HistoryKey?
            if provider == .gemini, !draft.messages.contains(where: { $0.role == .assistant }) {
                // Gemini 的回退可能撤销最后一个回答，整段会话随之不再符合导入条件。
                conversation = nil
                if previous != nil { remove = key }
            }
            let messagesChanged = conversation?.messages != previous?.messages
            if !messagesChanged, conversation?.session == previous?.session { conversation = nil }
            result.writes += try archive.save(conversation, sources: changed, remove: remove,
                                              replaceMessages: messagesChanged)
            sources.merge(changed) { $1 }
        }

        mutating func checkpoint(_ versions: [String: HistorySource], removing: [String] = []) throws {
            let changed = versions.filter { sources[$0.key] != $0.value }
            result.writes += try archive.save(nil, sources: changed, removedSources: removing)
            sources.merge(changed) { $1 }
            for path in removing { sources.removeValue(forKey: path) }
        }
    }
}

extension HistoryScanner {
    private struct ChatSource {
        let file: URL
        var codexThread: HistoryCodex.Thread?
    }

    func hasChatSource(_ key: HistoryKey) throws -> Bool {
        try chatSourceModifiedAt(key) != nil
    }

    func chatSourceModifiedAt(_ key: HistoryKey) throws -> Date? {
        guard let source = try chatSource(key) else { return nil }
        return HistorySource.read(source.file)?.date
    }

    func recordContinuation(_ key: HistoryKey, from origin: HistoryKey) throws {
        try archive.store.writeHistory { db in
            try HistorySQLite.run(db, """
                INSERT OR IGNORE INTO history_continuations
                    (provider, session_id, from_node_id, from_session_id) VALUES (?, ?, ?, ?)
                """, [.text(key.provider.rawValue), .text(key.sessionID), .text(origin.nodeID), .text(origin.sessionID)])
        }
    }

    func archiveChat(_ key: HistoryKey, notify: Bool = true) throws -> HistoryArchive.Conversation? {
        try queue.sync {
            let (conversation, result) = try archive.read { db -> (HistoryArchive.Conversation?, HistoryScanResult) in
                var round = Round(archive: archive, db: db, nodeID: nodeID, sources: [:],
                                  origins: try HistoryArchive.continuations(db, nodeID: nodeID), pending: [])
                if let source = try chatSource(key), let version = HistorySource.read(source.file) {
                    let origin = round.originLookup(key.provider)
                    let draft: HistoryDraft?
                    switch key.provider {
                    case .claude: draft = try HistoryExtractors.claude(source.file, origin: origin)
                    case .antigravity:
                        draft = try HistoryExtractors.antigravity(source.file, id: key.sessionID, origin: origin)
                    case .grok where source.file.lastPathComponent != "chat_history.jsonl":
                        draft = try HistoryExtractors.grokHost(source.file, session: grokHostSession(key.sessionID),
                                                               origin: origin)
                    case .grok:
                        let summary = source.file.deletingLastPathComponent().appendingPathComponent("summary.json")
                        draft = try HistoryExtractors.grok(source.file, summary: summary, origin: origin)
                    case .codex:
                        let root = home.appendingPathComponent(".codex")
                        let history = root.appendingPathComponent("thread_history_1.sqlite")
                        let projected = source.codexThread.flatMap { thread in
                            try? HistoryCodex.project(history, threads: [thread], extract: [thread.id], origin: origin)
                                .drafts.first
                        }
                        let raw = source.file.pathExtension == "jsonl"
                            ? try HistoryCodex.rollout(source.file, thread: source.codexThread, origin: origin) : nil
                        // CLI 刚退出时投影可能尚未追上 rollout。两份来源选正文更完整的一份。
                        if let raw, raw.messages.count > projected?.messages.count ?? 0 { draft = raw }
                        else { draft = projected ?? raw }
                    case .gemini: draft = nil
                    }
                    if let draft, draft.id == key.sessionID, HistorySource.read(source.file) == version {
                        // Codex 的 SQLite 进度仍由全量扫描提交，否则会跳过其他线程的更新。
                        let partial = key.provider == .codex || source.file.lastPathComponent == "chat_history.jsonl"
                        try round.save(draft, provider: key.provider, modified: version.date,
                                       changed: partial ? [:] : [source.file.path: version],
                                       mayLag: key.provider == .codex)
                    }
                }
                return (try HistoryArchive.existing(db, for: key), round.result)
            }
            if notify && result.writes > 0 { announceChatArchive() }
            return conversation
        }
    }

    func announceChatArchive() {
        queue.async { [weak self] in
            guard let self else { return }
            var notification = self.scans.value ?? HistoryScanResult()
            notification.writes = 1
            self.scans.send(notification)
        }
    }

    private func chatSource(_ key: HistoryKey) throws -> ChatSource? {
        guard key.nodeID == nodeID, HistoryChatCLI.validID(key.sessionID) else { return nil }
        let id = key.sessionID
        func existing(_ files: [URL]) -> URL? { files.first { HistorySource.read($0) != nil } }
        let file: URL?
        switch key.provider {
        case .claude:
            file = existing(children(home.appendingPathComponent(".claude/projects")).map {
                $0.appendingPathComponent(id + ".jsonl")
            })
        case .grok:
            let name = id + ".jsonl"
            if let file = grokTranscripts().first(where: { $0.lastPathComponent == name }) { return ChatSource(file: file) }
            // 与定时扫描一致：新日志归档过，就不能再用迁移前的旧文件。
            let suffix = "/agent-transcripts/\(id)/\(name)"
            if try archive.read({ try HistoryArchive.sources($0) }).keys.contains(where: { $0.hasSuffix(suffix) }) { return nil }
            file = existing(children(home.appendingPathComponent(".grok/sessions")).map {
                $0.appendingPathComponent("\(id)/chat_history.jsonl")
            })
        case .antigravity:
            let logs = home.appendingPathComponent(".gemini/antigravity-cli/brain/\(id)/.system_generated/logs")
            if let full = existing([logs.appendingPathComponent("transcript_full.jsonl")]) { return ChatSource(file: full) }
            // 与定时扫描一致：完整版归档过，就不能再用截断版，续聊改为带历史另开会话。
            // 目录枚举返回的路径可能已解析符号链接，因此只比较会话目录以下的部分。
            let suffix = "/brain/\(id)/.system_generated/logs/transcript_full.jsonl"
            if try archive.read({ try HistoryArchive.sources($0) }).keys.contains(where: { $0.hasSuffix(suffix) }) { return nil }
            file = existing([logs.appendingPathComponent("transcript.jsonl")])
        case .codex:
            let root = home.appendingPathComponent(".codex")
            let state = root.appendingPathComponent("state_5.sqlite")
            let thread = HistorySource.read(state) == nil ? nil : try HistoryCodex.threads(state, id: id).first
            if let path = Self.rolloutURL(thread?.rollout, in: root) {
                let raw = path.pathExtension == "zst" ? path.deletingPathExtension() : path
                if let file = existing([raw, raw.appendingPathExtension("zst")]) {
                    return ChatSource(file: file, codexThread: thread)
                }
            }
            return codexRollouts(root).first { Self.rolloutID($0) == id.lowercased() }
                .map { ChatSource(file: $0, codexThread: thread) }
        case .gemini: return nil
        }
        return file.map { ChatSource(file: $0) }
    }
}
