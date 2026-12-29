import Foundation

/// "连续 2 次 poll 未见即移除"规则：单次 ps/lsof 抖动（超时、被安全软件
/// 拦截）不应让所有会话瞬间读作已结束。
struct LivenessTracker {
    struct Result {
        var live = Set<String>()
        var claudeCwdCounts: [String: Int] = [:]
        /// 有登记文件的 Claude 会话 ID → 本轮状态
        var claudeSessions: [String: SessionTurn?] = [:]
        /// 进程 cwd（原样）→ 该目录下未持有 transcript fd 的 Gemini CLI 进程数
        var geminiCwdCounts: [String: Int] = [:]
        /// 运行中的 Antigravity（`agy`）进程数
        var antigravityCount = 0
        var grokSessions = Set<String>()
    }

    private(set) var missCounts: [String: Int] = [:]
    /// Claude 会话 ID → 最近一次读到的本轮状态，漏检宽限期内沿用
    private var claudeTurns: [String: SessionTurn] = [:]
    /// 终端 → 其中 Claude 会话上次用的键。登记文件出现或消失会换键，旧键要立刻
    /// 作废，否则宽限期里一个会话会算成两个存活会话。
    private var claudeKeys: [String: String] = [:]

    /// Gemini CLI 按终端跟踪：同一个会话只保留最新的匹配方式（打开的会话文件，
    /// 或者没打开时的 cwd），宽限期也按终端算。按键跟踪时，会话在两种方式
    /// 之间切换会让旧键留在宽限期里，一个会话算成两个存活会话。
    private enum GeminiMatch { case transcript(String), cwd(String) }
    private var gemini: [String: (match: GeminiMatch, misses: Int)] = [:]

    /// 键为 transcript 路径，或 cwd 回退的 "cwd#<encoded>#<i>"（claude），
    /// 或 "agy#<i>"（Antigravity）；Gemini CLI 另按进程跟踪。
    mutating func update(snapshots: [ProcessDiscovery.Snapshot]) -> Result {
        var seen = Set<String>()
        var cwdIndex: [String: Int] = [:]
        var agyIndex = 0
        var geminiSeen: [String: GeminiMatch] = [:]
        for snap in snapshots {
            var claudeKey: String?
            defer {
                if let claudeKey, !snap.tty.isEmpty {
                    if let old = claudeKeys[snap.tty], old != claudeKey { missCounts[old] = nil }
                    claudeKeys[snap.tty] = claudeKey
                }
            }
            if snap.kind == .gemini, !snap.antigravity {
                if let path = snap.transcriptPath { geminiSeen[snap.tty] = .transcript(path) }
                else if let cwd = snap.cwd { geminiSeen[snap.tty] = .cwd(cwd) }
            } else if let record = snap.claudeRecord {
                claudeKey = "claude#\(record.sessionID)"
                seen.insert("claude#\(record.sessionID)")
                claudeTurns[record.sessionID] = record.turn
            } else if let id = snap.grokSessionID {
                seen.insert("grok#\(id)")
            } else if let path = snap.transcriptPath {
                if snap.kind == .claude { claudeKey = path }
                seen.insert(path)
            } else if snap.antigravity {
                seen.insert("agy#\(agyIndex)")
                agyIndex += 1
            } else if let cwd = snap.cwd, snap.kind == .claude {
                let key = "cwd#\(sanitizedClaudeProjectPath(cwd))"
                let i = cwdIndex[key, default: 0]
                cwdIndex[key] = i + 1
                claudeKey = "\(key)#\(i)"
                seen.insert("\(key)#\(i)")
            }
        }
        for p in seen { missCounts[p] = 0 }
        for (p, n) in missCounts where !seen.contains(p) {
            if n + 1 >= 2 { missCounts.removeValue(forKey: p) } else { missCounts[p] = n + 1 }
        }
        claudeKeys = claudeKeys.filter { missCounts[$0.value] != nil }
        claudeTurns = claudeTurns.filter { missCounts["claude#\($0.key)"] != nil }
        for (tty, entry) in gemini where geminiSeen[tty] == nil {
            if entry.misses + 1 >= 2 { gemini.removeValue(forKey: tty) } else { gemini[tty]?.misses += 1 }
        }
        for (tty, match) in geminiSeen { gemini[tty] = (match, 0) }
        var result = Result()
        for entry in gemini.values {
            switch entry.match {
            case let .transcript(path): result.live.insert(path)
            case let .cwd(cwd): result.geminiCwdCounts[cwd, default: 0] += 1
            }
        }
        for key in missCounts.keys {
            if key.hasPrefix("cwd#") {
                let encoded = String(key.dropFirst(4).split(separator: "#")[0])
                result.claudeCwdCounts[encoded, default: 0] += 1
            } else if key.hasPrefix("claude#") {
                let id = String(key.dropFirst(7))
                result.claudeSessions.updateValue(claudeTurns[id], forKey: id)
            } else if key.hasPrefix("grok#") {
                result.grokSessions.insert(String(key.dropFirst(5)))
            } else if key.hasPrefix("agy#") {
                result.antigravityCount += 1
            } else {
                result.live.insert(key)
            }
        }
        return result
    }

    mutating func reset() {
        missCounts = [:]
        claudeTurns = [:]
        claudeKeys = [:]
        gemini = [:]
    }
}

// MARK: - 监视器
