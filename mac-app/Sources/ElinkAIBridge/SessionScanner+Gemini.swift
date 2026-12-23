import CryptoKit
import Foundation

extension SessionScanner {
    func scanGemini(live: Set<String>, cwdCounts: [String: Int],
                            antigravityLive: Int,
                            pricing: [String: ModelPricing]) -> [AgentSession] {
        let now = Date()
        let files: [(url: URL, mtime: Date)] = (StatusService.geminiChatFiles(
            at: geminiRoot, antigravityRoots: antigravityRoots) ?? []).compactMap { f in
            guard let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
                return nil
            }
            return (f, m)
        }.sorted {
            if $0.mtime != $1.mtime { return $0.mtime > $1.mtime }
            return $0.url.path < $1.url.path
        }
        // cwd 回退：Gemini CLI 的项目目录名是新版 ~/.gemini/projects.json 里登记的
        // 短名，未登记时是 cwd 的 sha256；该目录下有 N 个进程，则最新 N 个会话判活。
        // Antigravity 的进程与会话不能一一对应，有 N 个 agy 进程就判最新 N 个根会话。
        var liveByDir: [String: Int] = [:]
        if !cwdCounts.isEmpty {
            let names = geminiProjectNames()
            for (cwd, n) in cwdCounts { liveByDir[names[cwd] ?? Self.sha256Hex(cwd), default: 0] += n }
        }

        // Deduplicate Antigravity transcripts that share the same conversation ID across brain roots.
        var bestAgyByID: [String: (url: URL, mtime: Date, isOpen: Bool)] = [:]
        for (file, mtime) in files where Self.isAntigravityTranscript(file) {
            let sid = Self.antigravitySessionID(for: file)
            let isOpen = live.contains(file.path)
            if let existing = bestAgyByID[sid] {
                let replace = (isOpen && !existing.isOpen)
                    || (isOpen == existing.isOpen && (mtime > existing.mtime
                        || (mtime == existing.mtime && file.path < existing.url.path)))
                if replace { bestAgyByID[sid] = (file, mtime, isOpen) }
            } else {
                bestAgyByID[sid] = (file, mtime, isOpen)
            }
        }
        let agyFiles: [(url: URL, mtime: Date)] = files.filter { file, _ in
            guard Self.isAntigravityTranscript(file) else { return false }
            return bestAgyByID[Self.antigravitySessionID(for: file)]?.url.path == file.path
        }

        var loadedAgyInfo: [String: GeminiInfo] = [:]
        var antigravityParents: [String: (parentID: String, meta: AntigravitySubagentMeta,
                                          parentMtime: Date, parentPath: String)] = [:]
        for (file, mtime) in agyFiles {
            let parentID = Self.antigravitySessionID(for: file)
            let subagents: [String: AntigravitySubagentMeta]
            if live.contains(file.path) || now.timeIntervalSince(mtime) < recentInterval {
                let info = cachedGeminiInfo(of: file, mtime: mtime, antigravity: true, pricing: pricing)
                loadedAgyInfo[file.path] = info
                subagents = info.subagents
            } else {
                subagents = cachedAntigravitySubagents(of: file, mtime: mtime)
            }
            for (childID, meta) in subagents where childID != parentID {
                let shouldReplace: Bool
                if let existing = antigravityParents[childID] {
                    shouldReplace = mtime > existing.parentMtime
                        || (mtime == existing.parentMtime && file.path < existing.parentPath)
                } else {
                    shouldReplace = true
                }
                if shouldReplace {
                    antigravityParents[childID] = (parentID, meta, mtime, file.path)
                }
            }
        }

        func rootAncestorID(of sessionID: String) -> String {
            var cur = sessionID
            var visited: Set<String> = [cur]
            while let rel = antigravityParents[cur] {
                guard visited.insert(rel.parentID).inserted else { break }
                cur = rel.parentID
            }
            return cur
        }

        func isKilledInChain(_ sessionID: String) -> Bool {
            var cur = sessionID
            var visited: Set<String> = [cur]
            while let rel = antigravityParents[cur] {
                if rel.meta.killed { return true }
                guard visited.insert(rel.parentID).inserted else { break }
                cur = rel.parentID
            }
            return false
        }

        var agySeen = 0
        var liveAgyPaths = Set<String>()
        var liveAgyRootIDs = Set<String>()
        for (file, _) in agyFiles {
            let sessionID = Self.antigravitySessionID(for: file)
            let rel = antigravityParents[sessionID]
            if live.contains(file.path) {
                liveAgyPaths.insert(file.path)
                if !isKilledInChain(sessionID) {
                    liveAgyRootIDs.insert(rootAncestorID(of: sessionID))
                }
            } else if rel == nil {
                if agySeen < antigravityLive {
                    liveAgyPaths.insert(file.path)
                    liveAgyRootIDs.insert(sessionID)
                }
                agySeen += 1
            }
        }

        var dirSeen: [String: Int] = [:]
        var out: [AgentSession] = []
        for (file, mtime) in files {
            let antigravity = Self.isAntigravityTranscript(file)
            if antigravity {
                let sessionID = Self.antigravitySessionID(for: file)
                guard bestAgyByID[sessionID]?.url.path == file.path else { continue }
                let rel = antigravityParents[sessionID]
                let isLive = liveAgyPaths.contains(file.path)
                let keepSubagent = rel != nil && !isKilledInChain(sessionID)
                    && liveAgyRootIDs.contains(rootAncestorID(of: sessionID))
                let keepRoot = rel == nil && liveAgyRootIDs.contains(sessionID)
                guard isLive || now.timeIntervalSince(mtime) < recentInterval || keepSubagent || keepRoot else { continue }
                let info = loadedAgyInfo[file.path]
                    ?? cachedGeminiInfo(of: file, mtime: mtime, antigravity: true, pricing: pricing)
                out.append(AgentSession(
                    id: file.path,
                    kind: .gemini,
                    title: info.title,
                    snippet: info.snippet,
                    model: info.model,
                    lastModified: mtime,
                    transcript: info.transcript,
                    threadID: info.sessionID,
                    parentID: rel?.parentID,
                    nickname: rel?.meta.nickname,
                    isLive: isLive,
                    lastActivity: info.activity ?? mtime,
                    tokensPerSecond: info.rate,
                    metrics: info.metrics, projectDirectory: info.directory, isAntigravity: true
                ))
            } else {
                // 已按打开的文件精确判活的会话不占兜底名额，名额只分给未匹配的会话
                var isLive = live.contains(file.path)
                if !isLive {
                    let dir = file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                    let idx = dirSeen[dir, default: 0]
                    dirSeen[dir] = idx + 1
                    isLive = idx < liveByDir[dir, default: 0]
                }
                guard isLive || now.timeIntervalSince(mtime) < recentInterval else { continue }
                let info = cachedGeminiInfo(of: file, mtime: mtime, antigravity: false, pricing: pricing)
                out.append(AgentSession(
                    id: file.path,
                    kind: .gemini,
                    title: info.title,
                    snippet: info.snippet,
                    model: info.model,
                    lastModified: mtime,
                    transcript: info.transcript,
                    threadID: info.sessionID,
                    isLive: isLive,
                    lastActivity: info.activity ?? mtime,
                    tokensPerSecond: info.rate,
                    metrics: info.metrics, projectDirectory: info.directory, isAntigravity: false
                ))
            }
        }

        let subagentMeta = antigravityParents.mapValues(\.meta)
        return Self.groupAntigravity(out, subagentMeta: subagentMeta)
    }

    static func groupAntigravity(_ sessions: [AgentSession],
                                 subagentMeta: [String: AntigravitySubagentMeta] = [:]) -> [AgentSession] {
        var geminiCLI: [AgentSession] = []
        var agyNodes: [AgentSession] = []
        for s in sessions {
            if s.isAntigravity { agyNodes.append(s) } else { geminiCLI.append(s) }
        }
        guard !agyNodes.isEmpty else { return geminiCLI }

        let byID = Dictionary(agyNodes.map { ($0.threadID, $0) }, uniquingKeysWith: { first, _ in first })
        func isKilled(_ n: AgentSession) -> Bool {
            var cur = n
            var visited: Set<String> = [cur.threadID]
            while true {
                if subagentMeta[cur.threadID]?.killed == true { return true }
                guard let p = cur.parentID, let parent = byID[p],
                      visited.insert(parent.threadID).inserted else { return false }
                cur = parent
            }
        }
        func rootKey(_ n: AgentSession) -> String {
            guard n.parentID != nil else { return n.id }
            var cur = n
            var path: [String] = [cur.threadID]
            var indexByID: [String: Int] = [cur.threadID: 0]
            while let p = cur.parentID, let parent = byID[p] {
                if let cycleStart = indexByID[parent.threadID] {
                    let cycleIDs = path[cycleStart...]
                    let canonical = cycleIDs.min { lhs, rhs in
                        guard let a = byID[lhs], let b = byID[rhs] else { return lhs < rhs }
                        if a.lastModified != b.lastModified { return a.lastModified > b.lastModified }
                        return a.id < b.id
                    } ?? cur.threadID
                    return byID[canonical]?.id ?? canonical
                }
                indexByID[parent.threadID] = path.count
                path.append(parent.threadID)
                cur = parent
            }
            return cur.id
        }

        var groupOrder: [String] = []
        var groups: [String: [AgentSession]] = [:]
        for n in agyNodes {
            let key = rootKey(n)
            if groups[key] == nil { groupOrder.append(key) }
            groups[key, default: []].append(n)
        }

        var grouped: [AgentSession] = []
        for key in groupOrder {
            guard let members = groups[key], !members.isEmpty else { continue }
            let ordered = members.sorted {
                if $0.lastModified != $1.lastModified { return $0.lastModified > $1.lastModified }
                return $0.id < $1.id
            }
            var parent = ordered.first { $0.id == key } ?? ordered[0]
            var kids = ordered.filter { $0.id != parent.id }
            if isKilled(parent) {
                parent.isLive = false
            }
            for i in kids.indices {
                if isKilled(kids[i]) {
                    kids[i].isLive = false
                } else if kids[i].isLive {
                    parent.isLive = true
                }
            }
            if parent.isLive {
                for i in kids.indices where !isKilled(kids[i]) {
                    kids[i].isLive = true
                }
            }
            parent.children = kids
            grouped.append(parent)
        }
        return geminiCLI + grouped
    }

    private enum PendingAntigravityTool {
        case invoke(nickname: String?)
        case kill([String])
        case killAll
        case other
    }

    private static let invokeSubagentNeedle = Data("invoke_subagent".utf8)

    private func cachedAntigravitySubagents(of file: URL, mtime: Date) -> [String: AntigravitySubagentMeta] {
        let path = file.path
        touchedSubagents.insert(path)
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
        if let hit = antigravitySubagentCache[path], hit.size == size, hit.mtime == mtime {
            return hit.subagents
        }
        if let hit = geminiCache[path], hit.size == size, hit.mtime == mtime {
            antigravitySubagentCache[path] = (size, mtime, hit.info.subagents)
            return hit.info.subagents
        }
        let subagents: [String: AntigravitySubagentMeta]
        if let data = try? Data(contentsOf: file),
           data.range(of: Self.invokeSubagentNeedle) != nil,
           let text = String(data: data, encoding: .utf8) {
            let records = text.split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            }
            subagents = Self.antigravitySubagents(from: records)
        } else {
            subagents = [:]
        }
        antigravitySubagentCache[path] = (size, mtime, subagents)
        return subagents
    }

    static func antigravitySubagents(from messages: [[String: Any]]) -> [String: AntigravitySubagentMeta] {
        let createdMarker = "Created the following subagent:"
        var pendingByStep: [Int: PendingAntigravityTool] = [:]
        var pendingUnindexed: [PendingAntigravityTool] = []
        var subagents: [String: AntigravitySubagentMeta] = [:]
        for msg in messages {
            let type = msg["type"] as? String
            let stepIndex: Int?
            if let num = msg["step_index"] as? NSNumber {
                let raw = num.intValue
                stepIndex = raw >= 0 ? raw : nil
            } else {
                stepIndex = nil
            }
            if type == "USER_INPUT" {
                pendingUnindexed.removeAll()
            } else if type == "PLANNER_RESPONSE", let calls = msg["tool_calls"] as? [[String: Any]] {
                pendingUnindexed.removeAll()
                for (k, call) in calls.enumerated() {
                    let pending: PendingAntigravityTool
                    let name = call["name"] as? String
                    let args = call["args"] as? [String: Any] ?? [:]
                    if name == "invoke_subagent" {
                        let nickname = decodeAntigravityString(args["Role"])
                            ?? decodeAntigravityString(args["TypeName"])
                        pending = .invoke(nickname: nickname)
                    } else if name == "manage_subagents" {
                        let action = decodeAntigravityString(args["Action"])?.lowercased()
                        if action == "kill" {
                            pending = .kill(decodeAntigravityStringArray(args["ConversationIds"]))
                        } else if action == "kill_all" {
                            pending = .killAll
                        } else {
                            pending = .other
                        }
                    } else {
                        pending = .other
                    }
                    if let stepIndex {
                        let (s1, o1) = stepIndex.addingReportingOverflow(1)
                        let (s2, o2) = s1.addingReportingOverflow(k)
                        if !o1, !o2, s2 >= 0 {
                            pendingByStep[s2] = pending
                        }
                    } else if msg["step_index"] == nil {
                        pendingUnindexed.append(pending)
                    }
                }
            } else if type == "GENERIC" {
                let status = (msg["status"] as? String)?.uppercased()
                let isSuccess = status == nil || status == "DONE" || status == "SUCCESS" || status == "COMPLETED"
                let isFailure = status == "ERROR" || status == "FAILED" || status == "CANCELLED" || status == "CANCELED"
                guard isSuccess || isFailure else { continue }
                let pending: PendingAntigravityTool?
                if let stepIndex {
                    pending = pendingByStep.removeValue(forKey: stepIndex)
                } else if msg["step_index"] == nil, !pendingUnindexed.isEmpty {
                    pending = pendingUnindexed.removeFirst()
                } else {
                    pending = nil
                }
                guard let pending, isSuccess else { continue }
                switch pending {
                case .invoke(let nickname):
                    guard let content = geminiText(msg["content"], dropInjectedParts: false),
                          let markerRange = content.range(of: createdMarker),
                          let jsonObject = extractBalancedJSONObject(from: content[markerRange.upperBound...]),
                          let parsed = try? JSONSerialization.jsonObject(with: Data(jsonObject.utf8)) as? [String: Any],
                          let rawID = parsed["conversationId"] as? String else { continue }
                    let childID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !childID.isEmpty else { continue }
                    subagents[childID] = AntigravitySubagentMeta(nickname: nickname, killed: false)
                case .kill(let ids):
                    for id in ids {
                        if let existing = subagents[id] {
                            subagents[id] = AntigravitySubagentMeta(nickname: existing.nickname, killed: true)
                        }
                    }
                case .killAll:
                    for (id, existing) in subagents {
                        subagents[id] = AntigravitySubagentMeta(nickname: existing.nickname, killed: true)
                    }
                case .other:
                    break
                }
            }
        }
        return subagents
    }

    private static func decodeAntigravityString(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let decoded: String
        if raw.hasPrefix("\""),
           let parsed = try? JSONSerialization.jsonObject(
               with: Data(raw.utf8), options: .fragmentsAllowed) as? String {
            decoded = parsed
        } else {
            decoded = raw
        }
        let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func decodeAntigravityStringArray(_ value: Any?) -> [String] {
        if let array = value as? [String] {
            return array.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        if let raw = value as? String,
           let parsed = try? JSONSerialization.jsonObject(
               with: Data(raw.utf8), options: .fragmentsAllowed) as? [String] {
            return parsed.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        return []
    }

    private static func extractBalancedJSONObject(from text: Substring) -> String? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var i = start
        while i < text.endIndex {
            let ch = text[i]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(text[start...i])
                    }
                }
            }
            i = text.index(after: i)
        }
        return nil
    }

    /// Antigravity 把用户输入包在 `<USER_REQUEST>` 里，取出正文；其余已知的
    /// 注入块（设置变更、系统消息、附加元数据、会话上下文）不当摘要。真实消息
    /// 以 `<div>` 等开头时照常显示。
    /// Antigravity 和 Gemini CLI（bundle 里的 `<..._context>` 等）注入消息的标签
    private static let injectedGeminiTags = [
        "<USER_SETTINGS_CHANGE>", "<SYSTEM_MESSAGE>", "<ADDITIONAL_METADATA>",
        "<session_context>", "<hook_context>", "<project_context>", "<extension_context>",
        "<global_context>", "<untrusted_context>", "<user_project_memory>", "<activated_skill>",
    ]

    static func geminiSnippetText(_ text: String) -> String? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = "<USER_REQUEST>"
        if trimmed.hasPrefix(request) {
            trimmed = String(trimmed.dropFirst(request.count))
            if let end = trimmed.range(of: "</USER_REQUEST>") { trimmed = String(trimmed[..<end.lowerBound]) }
            // 包在 USER_REQUEST 里的就是用户原话，不再清理注入块
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        // 非交互 SessionStart hook 把注入块前置在正文前：只剥开头的完整块，正文里提到的
        // 标签原样保留；开头的块没有闭合标签时整条都是注入
        var stripped = true
        while stripped {
            stripped = false
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
            for open in Self.injectedGeminiTags where trimmed.hasPrefix(open) {
                guard let end = trimmed.range(of: "</" + open.dropFirst()) else { return nil }
                trimmed.removeSubrange(..<end.upperBound)
                stripped = true
            }
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 摘要与展开区显示的消息正文。Gemini CLI 在 `content` 展开了 @文件引用等内容时
    /// 另存用户原话 `displayContent`，原样显示；否则回退到清理过注入块的 `content`。
    private static func geminiDisplayText(_ msg: [String: Any]) -> String? {
        if let display = geminiText(msg["displayContent"], dropInjectedParts: false)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !display.isEmpty {
            return display
        }
        return geminiText(msg["content"]).flatMap(geminiSnippetText)
    }

    private static func geminiText(_ content: Any?, dropInjectedParts: Bool = true) -> String? {
        if let s = content as? String { return s }
        guard let parts = content as? [[String: Any]] else { return nil }
        // BeforeAgent hook 把注入块作为单独分段追加：整段恰好是一个注入块（开标签开头、
        // 第一个闭标签落在段尾）的分段在拼接前丢弃；前置注入块后面跟着正文的分段保留
        let text = parts.compactMap { $0["text"] as? String }.filter { part in
            guard dropInjectedParts else { return true }
            let t = part.trimmingCharacters(in: .whitespacesAndNewlines)
            return !injectedGeminiTags.contains { open in
                t.hasPrefix(open) && t.range(of: "</" + open.dropFirst())?.upperBound == t.endIndex
            }
        }.joined()
        return text.isEmpty ? nil : text
    }

    /// 重放 Gemini CLI `.jsonl` 操作日志，得到当前的元数据与消息列表，规则与
    /// Gemini CLI 自己的 chatRecordingService 一致：消息行按 `id` 插入或原位覆盖，
    /// `$set.messages` 整体替换，`$patch` 改内容 / 删除 / 重排，`$rewindTo` 删掉
    /// 该条及其后（找不到就清空）。
    static func replayGeminiLog(_ records: [[String: Any]])
        -> (meta: [String: Any], messages: [[String: Any]]) {
        var meta: [String: Any] = [:]
        var ids: [String] = []
        var byID: [String: [String: Any]] = [:]
        func upsert(_ message: [String: Any]) {
            guard let id = message["id"] as? String else { return }
            if byID[id] == nil { ids.append(id) }
            byID[id] = message
        }
        func patch(_ update: [String: Any]) {
            guard let id = update["id"] as? String, var message = byID[id],
                  let content = update["content"] else { return }
            message["content"] = content
            byID[id] = message
        }
        for record in records {
            if let target = record["$rewindTo"] as? String {
                if let i = ids.firstIndex(of: target) {
                    for id in ids[i...] { byID[id] = nil }
                    ids.removeSubrange(i...)
                } else {
                    ids = []
                    byID = [:]
                }
            } else if let p = record["$patch"] as? [String: Any] {
                patch(p)
                (p["updates"] as? [[String: Any]] ?? []).forEach(patch)
                for id in p["removeIds"] as? [String] ?? [] where byID.removeValue(forKey: id) != nil {
                    ids.removeAll { $0 == id }
                }
                if let order = p["orderIds"] as? [String] {
                    var seen = Set<String>()
                    let ordered = order.filter { byID[$0] != nil && seen.insert($0).inserted }
                    ids = ids.filter { !seen.contains($0) } + ordered
                }
            } else if record["id"] is String {
                upsert(record)
            } else if let set = record["$set"] as? [String: Any] {
                if let replacement = set["messages"] as? [[String: Any]] {
                    ids = []
                    byID = [:]
                    replacement.forEach(upsert)
                }
                meta.merge(set) { $1 }
            } else if record["sessionId"] is String {
                meta.merge(record) { $1 }
                (record["messages"] as? [[String: Any]] ?? []).forEach(upsert)
            }
        }
        return (meta, ids.compactMap { byID[$0] })
    }

    /// 从 Gemini CLI `.jsonl` 原始操作日志中提取所有产生过用量的消息（按 `id` 去重、
    /// 保留 `$rewindTo` / `$set.messages` 回退前已消耗的调用，与 `StatusService.geminiUsageEvents` 一致）。
    static func allGeminiUsageMessages(from records: [[String: Any]]) -> [[String: Any]] {
        var order: [String] = []
        var byID: [String: [String: Any]] = [:]
        var anonymous: [[String: Any]] = []
        for record in records {
            if record["$patch"] != nil || record["$rewindTo"] != nil { continue }
            for msg in StatusService.geminiRecordMessages(record) {
                if let id = msg["id"] as? String, !id.isEmpty {
                    if let existing = byID[id] {
                        var merged = msg
                        // 同 ID 后续替换若不带 tokens，保留已记录的有效用量（与 StatusService 口径一致）
                        if merged["tokens"] == nil, let oldTokens = existing["tokens"] {
                            merged["tokens"] = oldTokens
                        }
                        if (merged["model"] as? String ?? "").isEmpty, let oldModel = existing["model"] {
                            merged["model"] = oldModel
                        }
                        byID[id] = merged
                    } else {
                        order.append(id)
                        byID[id] = msg
                    }
                } else if msg["type"] is String {
                    anonymous.append(msg)
                }
            }
        }
        return order.compactMap { byID[$0] } + anonymous
    }

    /// Antigravity：brain/<id>/.system_generated/logs/transcript.jsonl
    static func isAntigravityTranscript(_ file: URL) -> Bool {
        file.lastPathComponent == "transcript.jsonl" && file.path.contains("/.system_generated/logs/")
    }

    private static func antigravitySessionID(for file: URL) -> String {
        file.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().lastPathComponent
    }

    private static func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// ~/.gemini/projects.json：{"projects": {"<cwd>": "<目录短名>"}}
    private func geminiProjectNames() -> [String: String] {
        let url = geminiRoot.deletingLastPathComponent().appendingPathComponent("projects.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return root["projects"] as? [String: String] ?? [:]
    }

    private func cachedGeminiInfo(of file: URL, mtime: Date, antigravity: Bool,
                                  pricing: [String: ModelPricing]) -> GeminiInfo {
        let path = file.path
        touched.insert(path)
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
        let database = antigravity ? AntigravityWorkspace.database(for: file) : nil
        let modified = try? database?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if let hit = geminiCache[path], hit.size == size, hit.mtime == mtime, hit.workspaceModified == modified,
           hit.pricing == pricing { return hit.info }
        let info = geminiInfo(of: file, mtime: mtime, antigravity: antigravity, pricing: pricing)
        geminiCache[path] = (size, mtime, modified, pricing, info)
        return info
    }

    private func geminiInfo(of file: URL, mtime: Date, antigravity: Bool,
                            pricing: [String: ModelPricing]) -> GeminiInfo {
        // Antigravity 的文件名与上两级目录都是固定的，会话 ID 是 brain 下的目录名
        var projectName = antigravity
            ? "Antigravity"
            : file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
        var sessionID = antigravity
            ? Self.antigravitySessionID(for: file)
            : file.deletingPathExtension().lastPathComponent
        guard let data = try? Data(contentsOf: file) else {
            return (projectName, sessionID, "", "", nil, nil, SessionMetrics(), [], nil, [:])
        }
        // 读取后核对文件版本（新建 URL 绕过 Foundation 的 resourceValues 缓存），
        // 避免 stat 之后、读取之前落盘导致旧 mtime 被误缓存为新回复的结束时间
        let afterRead = try? URL(fileURLWithPath: file.path)
            .resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let stableMtime: Date? = (afterRead?.contentModificationDate == mtime
                                  && afterRead?.fileSize == data.count) ? mtime : nil
        var meta: [String: Any] = [:]
        var messages: [[String: Any]] = []
        var usageMessages: [[String: Any]] = []
        // 按扩展名分流：只有一行的 `.jsonl` 也能整份解析成对象，不能拿来判断格式
        if file.pathExtension == "json" {
            let root = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            meta = root
            messages = root["messages"] as? [[String: Any]] ?? []
            usageMessages = messages
        } else if let text = String(data: data, encoding: .utf8) {
            let records = text.split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            }
            if antigravity {
                messages = records
                usageMessages = records
            } else {
                (meta, messages) = Self.replayGeminiLog(records)
                usageMessages = Self.allGeminiUsageMessages(from: records)
            }
        }
        if let sid = meta["sessionId"] as? String, !sid.isEmpty { sessionID = sid }
        let dirs = meta["directories"] as? [String] ?? []
        let directory = antigravity ? AntigravityWorkspace.directory(for: file)
            : AgentSession.localDirectory(dirs.count == 1 ? dirs.first : nil)
        if let directory { projectName = (directory as NSString).lastPathComponent }
        var model = ""
        var lastActivity: Date?
        var snippet = ""
        for msg in messages.reversed() {
            // Antigravity 的系统注入行不是对话活动
            if msg["source"] as? String == "SYSTEM" { continue }
            if model.isEmpty, let m = msg["model"] as? String, !m.isEmpty { model = m }
            // Gemini CLI 用 timestamp，Antigravity 用 created_at
            if lastActivity == nil, let ts = (msg["timestamp"] ?? msg["created_at"]) as? String {
                lastActivity = StatusService.timestamp(ts)
            }
            // content 可能是字符串，也可能是 [{"text": ...}] 分段
            let conversation = !antigravity || ["USER_INPUT", "PLANNER_RESPONSE"].contains(msg["type"] as? String ?? "")
            if snippet.isEmpty, conversation, let text = Self.geminiDisplayText(msg) {
                snippet = String(text.prefix(120))
            }
            if !model.isEmpty && lastActivity != nil && !snippet.isEmpty { break }
        }
        var observedEnds: [Int: Date] = [:]
        if antigravity {
            stateLock.lock()
            if let stableMtime, let last = messages.last,
               last["type"] as? String == "PLANNER_RESPONSE",
               (last["status"] as? String ?? "DONE") == "DONE",
               let step = (last["step_index"] as? NSNumber)?.intValue,
               antigravityStepEnds[file.path]?[step] == nil,
               let start = StatusService.timestamp(last["created_at"]) {
                let dt = stableMtime.timeIntervalSince(start)
                if dt > 0 && dt <= 600 {
                    antigravityStepEnds[file.path, default: [:]][step] = stableMtime
                }
            }
            observedEnds = antigravityStepEnds[file.path] ?? [:]
            stateLock.unlock()
        }
        // 实时指标（输出速率、当前上下文）取自重放后的当前对话分支；
        // 累计用量、缓存命中率与等价成本取自保留回退前记录的完整操作日志。
        let rate = Self.geminiOutputRate(messages, antigravity: antigravity,
                                         fileModified: stableMtime, observedEnds: observedEnds)
        let activeParsed = Self.parseGeminiSteps(messages, antigravity: antigravity,
                                                 fileModified: stableMtime, observedEnds: observedEnds,
                                                 pricing: pricing)
        let usageParsed = antigravity
            ? activeParsed
            : Self.parseGeminiSteps(usageMessages, antigravity: false,
                                    fileModified: stableMtime, observedEnds: observedEnds,
                                    pricing: pricing)
        let metrics = Self.summarizeMetrics(steps: usageParsed.steps, fallbackModel: model,
                                            explicitContextWindow: nil,
                                            hasUnpricedModels: !usageParsed.unpriced.isEmpty,
                                            currentContextOverride: activeParsed.steps.last?.contextTokens,
                                            currentModelOverride: activeParsed.steps.last(where: { !$0.model.isEmpty })?.model,
                                            hasCurrentContextOverride: !antigravity)
        let subagents = antigravity ? Self.antigravitySubagents(from: messages) : [:]
        return (projectName, sessionID, model, snippet, lastActivity, rate, metrics,
                geminiTranscript(messages, antigravity: antigravity), directory, subagents)
    }

    /// 展开区条目：Gemini CLI 的 `user` / `gemini`（含 `toolCalls`）与 Antigravity 的
    /// `USER_INPUT` / `PLANNER_RESPONSE`（含 `tool_calls`）。工具输出（Antigravity 的
    /// `GENERIC`）与系统注入行不进滚动区，与 Claude/Codex 一致。
    private func geminiTranscript(_ messages: [[String: Any]], antigravity: Bool) -> [TranscriptEntry] {
        var rows: [TranscriptEntry] = []
        // Antigravity 把一步里各次调用的输出依次写在紧随其后的步骤里
        var outputs: [Int: String] = [:]
        for msg in messages where msg["type"] as? String == "GENERIC" {
            if let step = msg["step_index"] as? Int { outputs[step] = msg["content"] as? String }
        }
        // 从最新的往回读，够数就停：长会话里旧工具行的详情拼出来也会被丢掉
        for msg in messages.reversed() {
            if rows.count >= Self.maxTranscriptEntries { break }
            var part: [TranscriptEntry] = []
            defer { rows.insert(contentsOf: part, at: 0) }
            if msg["source"] as? String == "SYSTEM" { continue }
            let type = msg["type"] as? String
            // 注入标签已由 geminiSnippetText 剔除，`<div>` 等开头的正文照常保留，只限长度
            let text = Self.geminiDisplayText(msg)
                .map { $0.count > 600 ? String($0.prefix(600)) + "…" : $0 }
            switch type {
            case "user", "USER_INPUT":
                if let text { part.append(TranscriptEntry(id: "", role: .user, title: "", text: text)) }
            case "gemini", "PLANNER_RESPONSE":
                if let text { part.append(TranscriptEntry(id: "", role: .assistant, title: "", text: text)) }
                let calls = (msg["toolCalls"] ?? msg["tool_calls"]) as? [[String: Any]] ?? []
                let step = msg["step_index"] as? Int
                for (index, call) in calls.enumerated() {
                    // Antigravity 的参数值是 JSON 编码过的字符串（`"\"ls -la\""`），先解一层；
                    // 它自带给人看的 toolSummary，有就优先用
                    var input: [String: Any] = [:]
                    for (k, v) in call["args"] as? [String: Any] ?? [:] {
                        if antigravity, let s = v as? String, s.hasPrefix("\""),
                           let decoded = try? JSONSerialization.jsonObject(
                               with: Data(s.utf8), options: .fragmentsAllowed) as? String {
                            input[k] = decoded
                        } else {
                            input[k] = v
                        }
                    }
                    let summary = (input["toolSummary"] as? String).map(oneLine) ?? toolSummary(input)
                    let id = call["id"] as? String ?? step.map { "step\($0).\(index)" } ?? ""
                    // 日志里的步骤号不可信，溢出时回绕成查不到，而不是崩溃
                    let output = call["resultDisplay"] as? String ?? step.flatMap { outputs[$0 &+ 1 &+ index] }
                    part.append(TranscriptEntry(id: id, role: .tool,
                                                title: (call["name"] as? String) ?? "tool", text: summary,
                                                detail: Self.toolDetail(Self.toolInput(input), output: output)))
                }
            default:
                continue
            }
        }
        return Self.identified(rows.suffix(Self.maxTranscriptEntries))
    }

    /// 计算 Gemini CLI / Antigravity 会话最近响应的输出速率（output tokens / 秒）。
    /// - Gemini CLI：`gemini` 消息的 `timestamp` 是响应完成时间，起点取前一条 `user`
    ///   消息或上一轮 `toolCalls` 的最晚完成时间；输出 token 合并 `output + thoughts`
    ///   （与 Claude/Codex 把思维链计入 `output_tokens` 的口径一致）。
    /// - Antigravity：`PLANNER_RESPONSE` 的 `created_at` 是生成起点；紧跟工具/模型
    ///   步骤时以下一条的 `created_at` 为生成终点；若处于文件末尾且已 `DONE`，
    ///   `transcript.jsonl` 是在步骤完成时落盘的，用文件 `mtime` 作终点（设 10 分钟
    ///   上限，避免文件被事后触碰导致失真），并按 `step_index` 缓存供后续轮次复用。
    static func geminiOutputRate(
        _ messages: [[String: Any]],
        antigravity: Bool,
        fileModified: Date? = nil,
        observedEnds: [Int: Date] = [:]
    ) -> Double? {
        var samples: [(tokens: Int, seconds: TimeInterval)] = []
        if antigravity {
            for i in messages.indices {
                let msg = messages[i]
                guard msg["type"] as? String == "PLANNER_RESPONSE",
                      (msg["status"] as? String ?? "DONE") == "DONE",
                      let out = (msg["output_tokens"] as? NSNumber)?.intValue, out > 0,
                      let start = StatusService.timestamp(msg["created_at"]) else { continue }
                let step = (msg["step_index"] as? NSNumber)?.intValue
                let end: Date?
                if messages.indices.contains(i + 1) {
                    let next = messages[i + 1]
                    if next["type"] as? String != "USER_INPUT",
                       next["source"] as? String != "USER_EXPLICIT",
                       next["source"] as? String != "SYSTEM" {
                        end = StatusService.timestamp(next["created_at"])
                    } else if let step {
                        end = observedEnds[step]
                    } else {
                        end = nil
                    }
                } else if let step, let recorded = observedEnds[step] {
                    end = recorded
                } else if let mtime = fileModified,
                          mtime.timeIntervalSince(start) <= 600 {
                    end = mtime
                } else {
                    end = nil
                }
                if let end {
                    let dt = end.timeIntervalSince(start)
                    if dt > 0 { samples.append((out, dt)) }
                }
            }
        } else {
            var lastInput: Date?
            for msg in messages {
                let type = msg["type"] as? String
                if type == "user" {
                    lastInput = StatusService.timestamp(msg["timestamp"])
                } else if type == "gemini" {
                    let ts = StatusService.timestamp(msg["timestamp"])
                    if let start = lastInput, let end = ts,
                       let tokens = msg["tokens"] as? [String: Any] {
                        let output = max(0, (tokens["output"] as? NSNumber)?.intValue ?? 0)
                        let thoughts = max(0, (tokens["thoughts"] as? NSNumber)?.intValue ?? 0)
                        let generated = output + thoughts
                        let dt = end.timeIntervalSince(start)
                        if generated > 0 && dt > 0 { samples.append((generated, dt)) }
                    }
                    let toolEnd = (msg["toolCalls"] as? [[String: Any]])?
                        .compactMap { StatusService.timestamp($0["timestamp"]) }
                        .max()
                    if let nextStart = toolEnd ?? ts { lastInput = nextStart }
                }
            }
        }
        let recent = samples.filter { $0.seconds > 0 }.suffix(Self.rateSamples)
        let tokens = recent.reduce(0) { $0 + $1.tokens }
        let seconds = recent.reduce(0) { $0 + $1.seconds }
        return tokens > 0 && seconds > 0 ? Double(tokens) / seconds : nil
    }
}
