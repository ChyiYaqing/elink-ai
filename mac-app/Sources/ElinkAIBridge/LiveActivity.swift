import SwiftUI

/// 把日志里最近一段实时内容接到已保存的对话上：工具调用挂在对应的消息后面，还没保存的消息接在末尾。
/// 两边没有共同的编号，按正文对齐。
final class LiveActivity {
    struct Item: Identifiable, Equatable {
        /// 打开会话期间不变，日志窗口往前移动时也一样
        let id: Int
        let entry: TranscriptEntry
    }

    enum Chunk: Identifiable, Equatable {
        case message(Item)
        case tools([Item])

        var id: Int {
            switch self {
            case let .message(item): return item.id
            case let .tools(items): return items.first?.id ?? -1
            }
        }
    }

    struct Merged: Equatable {
        /// 消息编号对应的工具调用，显示在这条消息后面
        var attached: [Int: [Item]] = [:]
        /// 最后一条已保存的消息之后的内容
        var tail: [Chunk] = []
        /// 一条都没对上，中间可能有缺，要和已保存的对话分开显示
        var separated = false
    }

    /// 日志窗口只有几十条，打开期间累积下来，正在看的工具调用不会消失
    private static let limit = 200
    /// 比累积的条数多，窗口里的消息都能找到对应的位置
    private static let searchDepth = 400
    private var session: String?
    private var transcript: [TranscriptEntry] = []
    private var items: [Item] = []
    private var source: (detail: UUID?, count: Int) = (nil, 0)
    private(set) var merged = Merged()
    /// 内容每变一次加一
    private(set) var version = 0

    /// 每次重绘都会调用，内容没变就直接返回。`detail` 标明消息来自哪一次读取，免得逐条比较正文。
    func update(_ live: AgentSession?, detail: UUID?, messages: ArraySlice<HistoryWorkspaceModel.Message>) -> Merged {
        guard live?.id != session || live?.transcript ?? [] != transcript || source != (detail, messages.count) else { return merged }
        if live?.id != session { items = [] }
        items = Self.extend(items, with: live?.transcript ?? [])
        (session, transcript, source) = (live?.id, live?.transcript ?? [], (detail, messages.count))
        merged = live == nil ? Merged() : Self.merge(items, into: messages.map(\.message))
        version += 1
        return merged
    }

    static func extend(_ items: [Item], with transcript: [TranscriptEntry]) -> [Item] {
        func same(_ a: TranscriptEntry, _ b: TranscriptEntry) -> Bool {
            guard a.role == b.role, a.title == b.title, a.text == b.text else { return false }
            // 工具调用大多有自己的编号，摘要相同也可能是两次调用；没有编号的由扫描器按位置编，不能比
            // 恢复会话会重写同一次调用，旧的那份编号后面会加上 #1
            func call(_ entry: TranscriptEntry) -> Substring { entry.id.prefix { $0 != "#" } }
            return a.role != .tool || call(a) == call(b) || a.id.contains("|tool|") || b.id.contains("|tool|")
        }
        // 窗口只会往后移，找到新内容的开头在旧内容里的位置；最后一条可能还在变长，不比
        let start = items.indices.first { index in
            let kept = items[index...].dropLast()
            return !kept.isEmpty && kept.count <= transcript.count && zip(kept, transcript).allSatisfy { same($0.entry, $1) }
        } ?? items.indices.last { index in
            // 两次读取之间推进得很快，只剩一条重叠
            transcript.first.map { same(items[index].entry, $0) } == true && index == items.count - 1
        } ?? items.endIndex
        let base = start < items.endIndex ? items[start].id : (items.last?.id ?? -1) + 1
        // 接不上就整段换掉，旧内容和新内容之间可能缺了一截
        let kept = start < items.endIndex ? items[..<start] : []
        return Array((kept + transcript.enumerated().map { Item(id: base + $0.offset, entry: $0.element) }).suffix(limit))
    }

    static func merge(_ items: [Item], into messages: [HistoryMessage]) -> Merged {
        var result = Merged()
        let spoken = items.indices.filter { items[$0].entry.role != .tool }
        let pairs = align(spoken.map { items[$0].entry }, messages)
        let matched = Dictionary(uniqueKeysWithValues: pairs.map { (spoken[$0.0], $0.1) })
        let lastMatch = pairs.last.map { spoken[$0.0] }
        result.separated = pairs.isEmpty && !spoken.isEmpty && !messages.isEmpty
        // 更早的消息没对上时，它们之前的工具调用也找不到归属
        let unplaced = pairs.first.flatMap { first in first.0 > 0 ? spoken[first.0 - 1] : nil } ?? -1
        // 对上的第一条之前的工具调用，属于它前面那条消息
        var position = pairs.first.map { $0.1 - 1 } ?? messages.count - 1

        for index in items.indices {
            let item = items[index]
            if let message = matched[index] { position = message; continue }
            let entry = item.entry
            if entry.role != .tool {
                // 夹在已保存的消息之间却没有保存的，是归档时有意略过的内容
                if let lastMatch, index < lastMatch { continue }
                // 一条回复分成几段时，归档会拼成一条。上一条完整对上整条正文时，这一条就是新的
                if index > 0, items[index - 1].entry.role == entry.role, messages.indices.contains(position),
                   messages[position].role.rawValue == entry.role.rawValue, messages[position].text.contains(spokenText(entry)),
                   isCut(items[index - 1].entry.text) || !matches(items[index - 1].entry, messages[position].text) { continue }
                // 归档里已经有更新的消息，只是正文整理得不一样，按顺序对应
                if position + 1 < messages.count, messages[position + 1].role.rawValue == entry.role.rawValue {
                    position += 1
                    continue
                }
                position = messages.count
                result.tail.append(.message(item))
            } else if position < messages.count, !(result.separated || messages.isEmpty) {
                // 第一条消息之前的调用没有地方可挂
                if position >= 0, index > unplaced { result.attached[messages[position].seq, default: []].append(item) }
            } else if case let .tools(group)? = result.tail.last {
                result.tail[result.tail.count - 1] = .tools(group + [item])
            } else {
                result.tail.append(.tools([item]))
            }
        }
        return result
    }

    /// 实时内容过长时只留开头，后面加省略号
    private static func isCut(_ text: String) -> Bool { text.count > 600 && text.hasSuffix("…") }

    private static func spokenText(_ entry: TranscriptEntry) -> String {
        let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return isCut(text) ? String(text.dropLast()) : text
    }

    static func matches(_ entry: TranscriptEntry, _ body: String) -> Bool {
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return isCut(text) ? body.hasPrefix(text.dropLast()) : body == text
    }

    /// 最长公共子序列：同样的短句出现多次时，靠前后文决定对上哪一条。返回两边的下标，从旧到新。
    /// 分不清时让较新的实时消息落空：多显示一条好过漏掉还没保存的新消息。
    private static func align(_ live: [TranscriptEntry], _ messages: [HistoryMessage]) -> [(Int, Int)] {
        let offset = max(0, messages.count - searchDepth)
        let saved = messages[offset...].map { ($0.role.rawValue, $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard !live.isEmpty, !saved.isEmpty else { return [] }
        let same = live.map { entry -> [Bool] in
            let text = spokenText(entry)
            let head = isCut(entry.text.trimmingCharacters(in: .whitespacesAndNewlines)) ? text : nil
            return saved.map { role, body in role == entry.role.rawValue && (head.map(body.hasPrefix) ?? (body == text)) }
        }
        var length = Array(repeating: Array(repeating: 0, count: saved.count + 1), count: live.count + 1)
        for i in live.indices {
            for j in saved.indices {
                length[i + 1][j + 1] = same[i][j] ? length[i][j] + 1 : max(length[i][j + 1], length[i + 1][j])
            }
        }
        var pairs: [(Int, Int)] = []
        var (i, j) = (live.count, saved.count)
        while i > 0, j > 0 {
            if length[i - 1][j] == length[i][j] {
                i -= 1
            } else if same[i - 1][j - 1] {
                pairs.append((i - 1, offset + j - 1))
                (i, j) = (i - 1, j - 1)
            } else { j -= 1 }
        }
        return pairs.reversed()
    }
}

/// 一组连续的工具调用，平时折叠成一行。
struct ToolGroupView: View {
    let items: [LiveActivity.Item]
    let theme: PanelTheme
    /// 正在进行的一组直接展开
    let running: Bool
    @State private var toggled = false
    @State private var expanded: Set<Int> = []

    private var open: Bool { running != toggled }

    static func summary(_ items: [LiveActivity.Item]) -> String {
        var seen = Set<String>()
        let names = items.map(\.entry.title).filter { seen.insert($0).inserted }
        return names.prefix(3).joined(separator: ", ") + (names.count > 3 ? "…" : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { toggled.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").frame(width: 12)
                    Text(tr("\(items.count) 次工具调用", items.count == 1 ? "1 tool call" : "\(items.count) tool calls"))
                        .fontWeight(.medium).monospacedDigit().fixedSize()
                    Text(Self.summary(items)).foregroundStyle(theme.textTertiary).lineLimit(1)
                }
                .font(.system(size: 11))
                .foregroundStyle(theme.textSecondary)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? tr("已展开", "Expanded") : tr("已折叠", "Collapsed"))
            .accessibilityIdentifier("tool-group")
            if open {
                ForEach(items) { item in
                    ToolCallRow(entry: item.entry, theme: theme, expanded: expanded.contains(item.id)) {
                        expanded.formSymmetricDifference([item.id])
                    }
                }
            }
        }
    }
}

struct ToolCallRow: View {
    let entry: TranscriptEntry
    let theme: PanelTheme
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let detail = entry.detail {
                Button(action: toggle) { summary(marker: expanded ? "▾ " : "▸ ") }
                    .buttonStyle(.plain)
                    .accessibilityValue(expanded ? tr("已展开", "Expanded") : tr("已折叠", "Collapsed"))
                if expanded {
                    Text(detail)
                        .foregroundStyle(theme.textSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                summary(marker: "")
                    .textSelection(.enabled)
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(theme.glassBackground, in: RoundedRectangle(cornerRadius: 6))
    }

    private func summary(marker: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(marker + entry.title)
                .fontWeight(.semibold)
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1)
                .layoutPriority(1)
            Text(entry.text)
                .foregroundStyle(theme.textTertiary)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
