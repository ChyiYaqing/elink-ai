import Foundation

extension AgentSession {
    /// 同一个会话在对话归档里的标识。推不出来时返回 nil，宁可显示两次也不误合并。
    func historyKey(localID: String) -> HistoryKey? {
        var node = localID
        var path = id
        if isRemote {
            let parts = id.split(separator: "\0", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[0].hasPrefix("cloud:") else { return nil }
            node = String(parts[0].dropFirst("cloud:".count))
            path = parts[1]
        }
        // 旧版本的设备没有传编号，只能从路径推；过长的路径只有哈希，推不出来
        let known = isRemote && !threadID.isEmpty ? threadID : nil
        guard known != nil || path.hasPrefix("/") else { return nil }
        let file = URL(fileURLWithPath: path)
        let name = file.deletingPathExtension().lastPathComponent
        let session: (provider: HistoryProvider, id: String?)
        switch kind {
        case .claude: session = (.claude, name)
        case .grok: session = (.grok, name)
        case .codex:
            // 没有线程编号时从文件名结尾取
            let suffix = String(name.suffix(36))
            session = (.codex, !threadID.isEmpty && threadID != path ? threadID
                : UUID(uuidString: suffix) == nil ? nil : suffix)
        case .gemini where isAntigravity: session = (.antigravity, SessionScanner.antigravitySessionID(for: file))
        // Gemini 的编号写在日志里，路径里没有
        case .gemini: session = (.gemini, threadID.isEmpty ? nil : threadID)
        }
        return (known ?? session.id).map { HistoryKey(nodeID: node, provider: session.provider, sessionID: $0) }
    }
}

/// 近期会话和已保存的对话合成的一个列表，同一个会话只出现一次。子代理跟着所属会话，不单独计数。
struct SessionLibrary {
    struct Recent: Identifiable {
        let session: AgentSession
        /// 搜索时在已保存的对话里命中的内容，按会话标识存放，包括子代理
        let hits: [String: HistoryWorkspaceModel.Row]
        /// 因为子代理符合条件才列出来，需要展开
        let childMatched: Bool
        var id: String { session.id }
    }

    /// 符合搜索和筛选条件的近期会话
    let recent: [Recent]
    /// 其余符合条件的对话
    let history: [HistoryWorkspaceModel.Row]
    /// 供筛选面板列选项和计数。子代理的项目与所属会话不同时，每个项目另列一条
    let all: [HistorySession]
    let total: Int

    init(recent roots: [AgentSession], localID: String, sessions: [HistorySession],
         rows: [HistoryWorkspaceModel.Row], filter: HistoryWorkspaceModel.Filter, keyword: String) {
        var keys: [String: HistoryKey] = [:]
        for session in roots.flatMap({ [$0] + $0.children }) { keys[session.id] = session.historyKey(localID: localID) }
        let members = Set(keys.values)
        var saved: [HistoryKey: HistorySession] = [:]
        var others: [HistorySession] = []
        for session in sessions {
            if members.contains(session.key) { saved[session.key] = session } else { others.append(session) }
        }
        var hits: [HistoryKey: HistoryWorkspaceModel.Row] = [:]
        var history: [HistoryWorkspaceModel.Row] = []
        for row in rows {
            if members.contains(row.id) { hits[row.id] = row } else { history.append(row) }
        }
        func archived(_ session: AgentSession) -> HistorySession {
            keys[session.id].flatMap { saved[$0] } ?? session.asHistory(key: keys[session.id], localID: localID)
        }
        func hit(_ session: AgentSession) -> HistoryWorkspaceModel.Row? {
            keyword.isEmpty ? nil : keys[session.id].flatMap { hits[$0] }
        }
        func matches(_ session: AgentSession) -> Bool {
            filter.includes(archived(session)) && (keyword.isEmpty || hit(session) != nil || session.mentions(keyword))
        }
        recent = roots.compactMap { root in
            let rootMatched = matches(root)
            let childMatched = (!keyword.isEmpty || !rootMatched) && root.children.contains(where: matches)
            guard rootMatched || childMatched else { return nil }
            var found: [String: HistoryWorkspaceModel.Row] = [:]
            for session in [root] + root.children { found[session.id] = hit(session) }
            return Recent(session: root, hits: found, childMatched: childMatched)
        }
        self.history = history
        all = roots.flatMap { root in
            let main = archived(root)
            var projects: Set = [main.projectDirectory]
            return [main] + root.children.map(archived).filter { projects.insert($0.projectDirectory).inserted }
        } + others
        total = roots.count + others.count
    }
}

private extension AgentSession {
    /// 还没保存的会话也要能筛选和计数
    func asHistory(key: HistoryKey?, localID: String) -> HistorySession {
        let provider: HistoryProvider
        switch kind {
        case .claude: provider = .claude
        case .codex: provider = .codex
        case .gemini: provider = isAntigravity ? .antigravity : .gemini
        case .grok: provider = .grok
        }
        let node = isRemote ? id.prefix { $0 != "\0" }.dropFirst("cloud:".count).description : localID
        return HistorySession(key: key ?? HistoryKey(nodeID: node, provider: provider, sessionID: id), title: title,
                              projectDirectory: projectDirectory, model: model, startedAt: lastModified,
                              updatedAt: effectiveActivity, continuedFrom: nil)
    }

    func mentions(_ keyword: String) -> Bool {
        ([CompactPopoverView.sessionTitle(self), prompt, snippet]
            + transcript.filter { $0.role != .tool }.map(\.text))
            .contains { $0.range(of: keyword, options: .caseInsensitive) != nil }
    }
}
