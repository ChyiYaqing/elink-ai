import Foundation
import HarnessKit

typealias HistoryChatCLI = HarnessID
typealias HistoryChatEvent = HarnessEvent
typealias HistoryChatAnswer = HarnessAnswer

extension HistoryChatCLI {
    init(provider: HistoryProvider) {
        switch provider {
        case .claude: self = .claude
        case .codex: self = .codex
        case .antigravity, .gemini: self = .agy
        case .grok: self = .grok
        }
    }

    var provider: HistoryProvider {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        case .agy: return .antigravity
        case .grok: return .grok
        }
    }

    func executable() -> String? {
        switch self {
        case .claude: return ClaudeDelegatedRefresh.claudeBinary() ?? UsageFetcher.cliBinary(rawValue, candidates: [])
        case .agy: return UsageFetcher.antigravityBinary()
        case .codex, .grok:
            let candidates = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
                .map { "\($0)/\(rawValue)" }
            return UsageFetcher.cliBinary(rawValue, candidates: candidates)
        }
    }

    /// 错误前可能有多行警告（如 Grok），界面只显示几行，从“Error:”那行开始取。
    static func failureText(_ stderr: String) -> String {
        guard let range = stderr.range(of: #"(?m)^Error: "#, options: .regularExpression) else { return stderr }
        return String(stderr[range.upperBound...])
    }
}

enum HistoryChatContext {
    static func prompt(_ question: String, history: [HistoryMessage], byteLimit: Int = 60_000) -> String {
        guard !history.isEmpty else { return question }
        let opening = "<elink-history>\n"
        let closing = "</elink-history>"
        func omitted(_ count: Int) -> String {
            count == 0 ? "" : tr("[已省略 \(count) 条较早消息]\n", "[\(count) earlier messages omitted]\n")
        }
        var suffix: [String] = []
        var size = opening.utf8.count + closing.utf8.count
        for message in history.reversed() {
            let escaped = message.text.replacingOccurrences(of: "</elink-history>", with: "&lt;/elink-history&gt;")
            let entry = "\(message.role.rawValue): \(escaped)\n"
            let nextSize = size + entry.utf8.count
            let note = omitted(history.count - suffix.count - 1)
            guard nextSize + note.utf8.count <= byteLimit else {
                if suffix.isEmpty {
                    let label = tr("[最近一条消息已截断]", "[Newest message truncated]")
                    let prefix = opening + note + label + "\n" + message.role.rawValue + ": "
                    let budget = byteLimit - prefix.utf8.count - closing.utf8.count - 1
                    if budget > 0 {
                        // 从 UTF-8 尾部取字节，丢掉起点处落在字符中间的续字节。
                        let tail = escaped.utf8.suffix(budget).drop(while: { $0 & 0xc0 == 0x80 })
                        return prefix + String(decoding: tail, as: UTF8.self) + "\n" + closing + "\n\n" + question
                    }
                }
                break
            }
            size = nextSize
            suffix.append(entry)
        }
        let note = omitted(history.count - suffix.count)
        guard size + note.utf8.count <= byteLimit else { return question }
        return opening + note + suffix.reversed().joined() + closing + "\n\n" + question
    }
}
