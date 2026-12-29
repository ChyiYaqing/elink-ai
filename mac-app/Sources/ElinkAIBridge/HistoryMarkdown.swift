import AppKit
import SwiftUI

final class HistoryMarkdown {
    enum Block {
        case prose(AttributedString)
        case heading(Int, AttributedString)
        case item(Int, String, AttributedString)
        case quote(AttributedString)
        case code(String, String)
        case table([[AttributedString]])
        case rule

        var visible: String {
            switch self {
            case let .prose(text), let .heading(_, text), let .quote(text): return String(text.characters)
            case let .item(_, marker, text): return marker + " " + String(text.characters)
            case let .code(_, text): return text
            case let .table(rows): return rows.map { $0.map { String($0.characters) }.joined(separator: " ") }.joined(separator: "\n")
            case .rule: return ""
            }
        }

        /// 含有关键词的那段文字。只看真能高亮的：不算列表符号，也不跨表格单元格拼接。
        func hitText(_ keyword: String) -> String? {
            let texts: [String]
            switch self {
            case let .prose(text), let .heading(_, text), let .quote(text), let .item(_, _, text): texts = [String(text.characters)]
            case let .code(_, text): texts = [text]
            case let .table(rows): texts = rows.joined().map { String($0.characters) }
            case .rule: texts = []
            }
            return texts.first { $0.range(of: keyword, options: [.caseInsensitive, .literal]) != nil }
        }

        /// 关键词跨过列表编号时（“12. 重启”）没有哪段文字单独含有它，要连编号一起看。
        func numberedHit(_ keyword: String) -> String? {
            guard case .item = self, visible.range(of: keyword, options: [.caseInsensitive, .literal]) != nil else { return nil }
            return visible
        }
    }

    private static let cache: NSCache<NSString, HistoryMarkdown> = {
        let cache = NSCache<NSString, HistoryMarkdown>()
        cache.countLimit = 700
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    static func cached(_ source: String) -> HistoryMarkdown {
        let key = source as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let value = HistoryMarkdown(source)
        cache.setObject(value, forKey: key, cost: source.utf8.count)
        return value
    }

    let blocks: [Block]
    let visible: String
    private let lengths: [Int]

    private static let literals = try! NSRegularExpression(
        pattern: #"!\[([^\]\n]*)\](?:\((?:[^()\n]|\([^()\n]*\))*\)|\[[^\]\n]*\])|<\/?[A-Za-z][A-Za-z0-9-]*(?:[\s/][^>\n]*)?>|<!--[^>\n]*-->"#)

    static func inline(_ source: String) -> AttributedString {
        let matches = literals.matches(in: source, range: NSRange(source.startIndex..., in: source))
        let protected = NSMutableString(string: source)
        let replacements = matches.compactMap { match -> (NSRange, String)? in
            let range = match.range(at: 1).location == NSNotFound ? match.range : match.range(at: 1)
            guard let swiftRange = Range(range, in: source) else { return nil }
            return (match.range, String(source[swiftRange]))
        }
        // 行内解析前保护 HTML 和图片替代文字，解析后作为普通文字放回原位。
        var marker = "\u{E000}"
        while source.contains(marker) { marker += "\u{E000}" }
        for (index, item) in replacements.enumerated().reversed() {
            protected.replaceCharacters(in: item.0, with: marker + String(index) + "\u{E001}")
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var rich = (try? AttributedString(markdown: protected as String, options: options)) ?? AttributedString(protected as String)
        for (index, item) in replacements.enumerated() {
            if let range = rich.range(of: marker + String(index) + "\u{E001}") {
                let attributes = rich[range].runs.first?.attributes ?? AttributeContainer()
                rich.replaceSubrange(range, with: AttributedString(item.1, attributes: attributes))
            }
        }
        // 只保留 Text 需要的属性，图片或其他 Markdown 附件属性不会进入视图。
        var safe = AttributedString()
        for run in rich.runs {
            var span = AttributedString(String(rich[run.range].characters))
            span.inlinePresentationIntent = run.inlinePresentationIntent
            if let link = run.link, canUse(link) { span.link = link }
            safe += span
        }
        return safe
    }

    static func canUse(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https": return url.host?.isEmpty == false
        case "file": return fileTarget(url) != nil
        default: return false
        }
    }

    static func fileTarget(_ url: URL) -> URL? {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              url.path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: url.path)
    }

    private init(_ source: String) {
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
        var parsed: [Block] = []
        var paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty { parsed.append(.prose(Self.inline(paragraph.joined(separator: "\n")))) }
            paragraph.removeAll(keepingCapacity: true)
        }
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let fenceSize = trimmed.prefix { $0 == trimmed.first }.count
            if fenceSize >= 3, let fence = trimmed.first,
               fence == "~" || (fence == "`" && !trimmed.dropFirst(fenceSize).contains("`")) {
                flush()
                let language = String(trimmed.dropFirst(fenceSize)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                i += 1
                while i < lines.count {
                    let line = lines[i]
                    let stripped = line.trimmingCharacters(in: .whitespaces)
                    if stripped.count >= fenceSize, stripped.allSatisfy({ $0 == fence }) { break }
                    code.append(line)
                    i += 1
                }
                parsed.append(.code(language, code.joined(separator: "\n")))
            } else if trimmed.isEmpty {
                flush()
            } else if let level = Self.heading(trimmed) {
                flush()
                parsed.append(.heading(level, Self.inline(String(trimmed.dropFirst(level + 1)))))
            } else if i + 1 < lines.count, trimmed.contains("|"), Self.tableDelimiter(lines[i + 1]) {
                flush()
                var rows = [Self.cells(line)]
                i += 2
                while i < lines.count, lines[i].contains("|"), !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    rows.append(Self.cells(lines[i]))
                    i += 1
                }
                parsed.append(.table(rows))
                continue
            } else if trimmed.count >= 3, let separator = trimmed.first,
                      "-*_".contains(separator), trimmed.allSatisfy({ $0 == separator || $0.isWhitespace }) {
                flush()
                parsed.append(.rule)
            } else if trimmed.hasPrefix(">") {
                flush()
                var quote: [String] = []
                while i < lines.count {
                    let line = lines[i].trimmingCharacters(in: .whitespaces)
                    guard line.hasPrefix(">") else { break }
                    let body = line.dropFirst()
                    quote.append(String(body.hasPrefix(" ") ? body.dropFirst() : body))
                    i += 1
                }
                parsed.append(.quote(Self.inline(quote.joined(separator: "\n"))))
                continue
            } else if let space = trimmed.firstIndex(of: " "), Self.listMarker(trimmed[..<space]) {
                flush()
                let marker = String(trimmed[..<space])
                let spaces = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                parsed.append(.item(min(3, spaces / 2), marker.count == 1 ? "•" : marker,
                                    Self.inline(String(trimmed[trimmed.index(after: space)...]))))
            } else {
                paragraph.append(line)
            }
            i += 1
        }
        flush()
        self.blocks = parsed
        let text = parsed.map(\.visible)
        self.visible = text.joined(separator: "\n")
        self.lengths = text.map(\.count)
    }

    private static func heading(_ line: String) -> Int? {
        let count = line.prefix { $0 == "#" }.count
        return (1...6).contains(count) && line.dropFirst(count).hasPrefix(" ") ? count : nil
    }

    private static func listMarker(_ marker: Substring) -> Bool {
        if ["-", "+", "*"].contains(marker) { return true }
        return marker.count > 1 && [".", ")"].contains(marker.last) && marker.dropLast().allSatisfy(\.isNumber)
    }

    private static func cellStrings(_ line: String) -> [String] {
        var cells = [""]
        var escaped = false
        var tick: Int = 0
        var pendingTicks = 0
        for character in line {
            if character == "`", !escaped {
                pendingTicks += 1
                cells[cells.count - 1].append(character)
                continue
            }
            if pendingTicks > 0 {
                if tick == 0 { tick = pendingTicks } else if tick == pendingTicks { tick = 0 }
                pendingTicks = 0
            }
            if character == "|", !escaped, tick == 0 { cells.append("") }
            else { cells[cells.count - 1].append(character) }
            escaped = character == "\\" && !escaped
        }
        cells = cells.map { $0.trimmingCharacters(in: .whitespaces) }
        if line.trimmingCharacters(in: .whitespaces).hasPrefix("|") && cells.first == "" { cells.removeFirst() }
        if line.trimmingCharacters(in: .whitespaces).hasSuffix("|"), cells.last == "" { cells.removeLast() }
        return cells
    }

    private static func cells(_ line: String) -> [AttributedString] { cellStrings(line).map(inline) }

    private static func tableDelimiter(_ line: String) -> Bool {
        let columns = cellStrings(line)
        return line.contains("|") && !columns.isEmpty && columns.allSatisfy { column in
            let core = column.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return !core.isEmpty && core.allSatisfy { $0 == "-" }
        }
    }

    func excerpt(_ keyword: String) -> String { Self.excerpt(visible, keyword: keyword) }

    static func excerpt(_ visible: String, keyword: String) -> String {
        guard !keyword.isEmpty, let hit = visible.range(of: keyword, options: [.caseInsensitive, .literal]) else {
            return String(visible.prefix(120))
        }
        let start = visible.index(hit.lowerBound, offsetBy: -60, limitedBy: visible.startIndex) ?? visible.startIndex
        let end = visible.index(hit.upperBound, offsetBy: 60, limitedBy: visible.endIndex) ?? visible.endIndex
        return String(visible[start..<end])
    }

    func preview(limit: Int = 1500) -> [Block] {
        var remaining = limit
        var preview: [Block] = []
        for (block, count) in zip(blocks, lengths) {
            if count > remaining {
                if preview.isEmpty {
                    if case let .code(language, code) = block { return [.code(language, String(code.prefix(limit)))] }
                    if case let .table(rows) = block {
                        var left = limit
                        var limited: [[AttributedString]] = []
                        for row in rows {
                            guard left > 0 else { break }
                            limited.append(row.map { cell in
                                let prefix = cell.characters.prefix(left)
                                left -= prefix.count
                                return AttributedString(cell[prefix.startIndex..<prefix.endIndex])
                            })
                        }
                        return [.table(limited)]
                    }
                    switch block {
                    case let .prose(text), let .heading(_, text), let .item(_, _, text), let .quote(text):
                        let prefix = text.characters.prefix(limit)
                        return [.prose(AttributedString(text[prefix.startIndex..<prefix.endIndex]))]
                    default: break
                    }
                }
                break
            }
            preview.append(block)
            remaining -= count
        }
        return preview
    }
}

private extension HistoryProvider {
    var pet: [String] {
        let pets = PixelPetSelection()
        switch self {
        case .claude: return PixelPet.option(for: .claude, id: pets.claude).art
        case .codex: return PixelPet.option(for: .codex, id: pets.codex).art
        case .gemini, .antigravity: return PixelPet.option(for: .gemini, id: pets.gemini).art
        case .grok: return PixelPet.grok
        }
    }

    func color(dark: Bool) -> Color {
        switch self {
        case .claude: return PanelTheme.claudeColor(dark: dark)
        case .codex: return PanelTheme.codexColor(dark: dark)
        case .gemini, .antigravity: return PanelTheme.geminiColor(dark: dark)
        case .grok: return PanelTheme.grokColor(dark: dark)
        }
    }
}

struct HistoryMarkdownMessage: View {
    let provider: HistoryProvider
    let label: String
    let sentAt: Date?
    let bodyText: String
    let keyword: String
    let theme: PanelTheme
    var collapsed = false
    /// 当前命中所在的消息才有，正文里第一处命中要放锚点。
    var hitID: String?

    var body: some View {
        let document = HistoryMarkdown.cached(bodyText)
        let preview = collapsed ? document.preview() : document.blocks
        let hiddenHit = collapsed && !keyword.isEmpty && !preview.contains { $0.hitText(keyword) != nil }
            ? document.blocks.lazy.compactMap { $0.hitText(keyword) }.first
                ?? (preview.contains { $0.numberedHit(keyword) != nil } ? nil : document.blocks.lazy.compactMap { $0.numberedHit(keyword) }.first) : nil
        let blocks = hiddenHit.map { [.prose(AttributedString(HistoryMarkdown.excerpt($0, keyword: keyword)))] } ?? preview
        let hit = hitID != nil && !keyword.isEmpty ? blocks.firstIndex { $0.hitText(keyword) != nil } : nil
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                PixelPetView(art: provider.pet, color: provider.color(dark: theme.dark)).frame(width: 18, height: 13)
                    .accessibilityHidden(true)
                Text(label).font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.textPrimary)
                if let sentAt {
                    Text(HistoryMessageTime.label(sentAt)).font(.system(size: 10))
                        .foregroundStyle(theme.textTertiary).help(HistoryMessageTime.full(sentAt))
                }
            }
            ForEach(blocks.indices, id: \.self) { index in
                block(blocks[index], first: index == 0, hit: index == hit)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
        .padding(.trailing, 24)
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            if url.isFileURL {
                if let file = HistoryMarkdown.fileTarget(url), FileManager.default.fileExists(atPath: file.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                }
                return .handled
            }
            return HistoryMarkdown.canUse(url) ? .systemAction : .discarded
        })
    }

    @ViewBuilder
    private func block(_ block: HistoryMarkdown.Block, first: Bool, hit: Bool) -> some View {
        switch block {
        case let .prose(text):
            readable(rich(text, hit: hit, spacing: 4).font(.system(size: 13)).lineSpacing(4))
        case let .heading(level, text):
            let size: CGFloat = level == 1 ? 17 : level == 2 ? 15 : level == 3 ? 14 : 13
            readable(rich(text, hit: hit, font: .systemFont(ofSize: size, weight: level == 1 ? .bold : .semibold))
                .font(.system(size: size, weight: level == 1 ? .bold : .semibold)))
                .padding(.top, first ? 0 : CGFloat(max(10, 18 - level * 2)))
        case let .item(level, marker, text):
            readable(HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(marker).frame(minWidth: 16, alignment: .leading).foregroundStyle(theme.textSecondary)
                rich(text, hit: hit, spacing: 4).lineSpacing(4)
            }.font(.system(size: 13)).padding(.leading, CGFloat(level * 18)))
        case let .quote(text):
            readable(HStack(spacing: 12) {
                Rectangle().fill(theme.textTertiary).frame(width: 3)
                rich(text, hit: hit, spacing: 4).font(.system(size: 13)).foregroundStyle(theme.textSecondary).lineSpacing(4)
            }.fixedSize(horizontal: false, vertical: true))
        case let .code(language, text):
            VStack(alignment: .leading, spacing: 0) {
                if !language.isEmpty {
                    Text(language).font(.system(size: 11)).foregroundStyle(theme.textSecondary)
                        .padding(.horizontal, 12).frame(height: 26)
                }
                ScrollView(.horizontal) {
                    rich(AttributedString(text), hit: hit, font: .monospacedSystemFont(ofSize: 12, weight: .regular), wraps: false).font(.system(size: 12, design: .monospaced))
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 12).padding(.vertical, 10)
                }
            }
            .background(theme.selectionFill, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.glassBorder))
        case let .table(rows):
            let target = hit ? firstHit(in: rows) : nil
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(rows.indices, id: \.self) { i in
                        GridRow {
                            ForEach(rows[i].indices, id: \.self) { j in
                                rich(rows[i][j], hit: target.map { $0 == (i, j) } ?? false, font: .systemFont(ofSize: 12, weight: i == 0 ? .semibold : .regular)).font(.system(size: 12, weight: i == 0 ? .semibold : .regular))
                                    .frame(minWidth: 56, maxWidth: 260, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 10).padding(.vertical, 6)
                            }
                        }
                        .background(i == 0 ? theme.selectionFill : Color.clear)
                        if i < rows.count - 1 { Rectangle().fill(theme.glassBorder).frame(height: 1) }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.glassBorder))
            }
        case .rule:
            Rectangle().fill(theme.glassBorder).frame(height: 1).padding(.vertical, 12)
        }
    }

    private func readable<V: View>(_ content: V) -> some View {
        content.frame(maxWidth: 720, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func firstHit(in rows: [[AttributedString]]) -> (Int, Int)? {
        for (i, row) in rows.enumerated() {
            if let j = row.firstIndex(where: { $0.range(of: keyword, options: [.caseInsensitive, .literal]) != nil }) { return (i, j) }
        }
        return nil
    }

    private func rich(_ value: AttributedString, hit: Bool = false, font: NSFont = .systemFont(ofSize: 13),
                      spacing: CGFloat = 0, wraps: Bool = true) -> some View {
        let source = value
        var value = value
        let runs = Array(value.runs)
        let paths = runs.compactMap { run -> String? in
            if let url = run.link {
                // 蓝字压在紫夜的卡片和表头上只有 3 点几，改用正文色加下划线
                value[run.range].foregroundColor = theme.textPrimary
                value[run.range].underlineStyle = Text.LineStyle(pattern: .solid, color: theme.statusInfo)
                return HistoryMarkdown.fileTarget(url)?.path ?? url.absoluteString
            }
            return nil
        }
        for run in runs where run.inlinePresentationIntent?.contains(.code) == true {
            value[run.range].font = .system(size: 12, design: .monospaced)
            value[run.range].backgroundColor = theme.selectionFill
        }
        if !keyword.isEmpty {
            var start = value.startIndex
            while start != value.endIndex,
                  let range = value[start...].range(of: keyword, options: [.caseInsensitive, .literal]),
                  !range.isEmpty {
                value[range].backgroundColor = theme.statusWarning.opacity(0.34)
                start = range.upperBound
            }
        }
        return Text(value).help(Array(Set(paths)).sorted().joined(separator: "\n"))
            .overlay {
                if hit, let hitID {
                    HistoryHitMarker(id: hitID, text: source, keyword: keyword, font: font, lineSpacing: spacing, wraps: wraps)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }
}

/// 搜索跳转的锚点：盖在文字上的看不见的视图，跳转时才量出第一处命中的位置。
struct HistoryHitMarker: NSViewRepresentable {
    /// 区分是哪条消息、折叠还是展开，跳转时不会认错还没移除的旧锚点。
    let id: String
    let text: AttributedString
    let keyword: String
    var font = NSFont.systemFont(ofSize: 13)
    var lineSpacing: CGFloat = 0
    var wraps = true

    func makeNSView(context: Context) -> HistoryHitProbeView { HistoryHitProbeView(marker: self) }
    func updateNSView(_ view: HistoryHitProbeView, context: Context) { view.marker = self }

    /// 换行点取决于每段的字体，粗体和行内代码要和正文一样排。
    private var styled: NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        let result = NSMutableAttributedString()
        for run in text.runs {
            let intent = run.inlinePresentationIntent ?? []
            var runFont = font
            if intent.contains(.code) {
                runFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
            } else {
                if intent.contains(.stronglyEmphasized) { runFont = .systemFont(ofSize: font.pointSize, weight: .bold) }
                if intent.contains(.emphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask) }
            }
            result.append(NSAttributedString(string: String(text[run.range].characters), attributes: [.font: runFont, .paragraphStyle: paragraph]))
        }
        return result
    }

    /// 用 TextKit 2 排，和 Text 实际画出来的行高一致；旧的 NSLayoutManager 遇到后备字体会撑高整行。
    func measure(_ size: CGSize) -> CGRect {
        let styled = styled, plain = styled.string
        let content = NSTextContentStorage(), layout = NSTextLayoutManager()
        // 右边多留 1 点，免得取整误差让最后一个字提前换行
        let container = NSTextContainer(size: CGSize(width: wraps ? size.width + 1 : .greatestFiniteMagnitude, height: 0))
        container.lineFragmentPadding = 0
        content.addTextLayoutManager(layout)
        layout.textContainer = container
        content.attributedString = styled
        var result = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let hit = plain.range(of: keyword, options: [.caseInsensitive, .literal]) else { return result }
        let characters = NSRange(hit, in: plain), start = content.documentRange.location
        guard let from = content.location(start, offsetBy: characters.location),
              let to = content.location(from, offsetBy: characters.length),
              let range = NSTextRange(location: from, end: to),
              let above = NSTextRange(location: start, end: to) else { return result }
        layout.ensureLayout(for: above)
        layout.enumerateTextSegments(in: range, type: .standard, options: []) { _, frame, _, _ in
            result = CGRect(x: min(frame.minX, size.width), y: frame.minY, width: max(1, frame.width), height: max(1, frame.height))
            return false
        }
        return result
    }
}

final class HistoryHitProbeView: NSView {
    var marker: HistoryHitMarker { didSet { measured = nil } }
    private var measured: (size: CGSize, rect: CGRect)?
    var id: String { marker.id }
    override var isFlipped: Bool { true }

    init(marker: HistoryHitMarker) {
        self.marker = marker
        super.init(frame: .zero)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// 不拦鼠标，正文仍可选中和点链接。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 命中的那一行。长文本排版不便宜，大小没变就用上一次的结果。
    var hitRect: CGRect {
        if let measured, measured.size == bounds.size { return measured.rect }
        let rect = marker.measure(bounds.size)
        measured = (bounds.size, rect)
        return rect
    }

    /// 由内到外逐层滚动：宽代码和表格先横向滚到命中处，再把那一行放到消息列表中间。
    /// 返回这次有没有移动。
    func reveal() -> Bool {
        var moved = false
        let hit = hitRect
        var next = enclosingScrollView
        while let scroll = next, let document = scroll.documentView {
            let target = convert(hit, to: document), visible = scroll.documentVisibleRect
            func origin(_ shown: (CGFloat, CGFloat), _ hit: (CGFloat, CGFloat), _ all: (CGFloat, CGFloat)) -> CGFloat {
                if hit.0 >= shown.0 + 24, hit.1 <= shown.1 - 24 { return shown.0 }
                let length = shown.1 - shown.0
                return max(all.0, min((hit.0 + hit.1 - length) / 2, all.1 - length))
            }
            let bounds = document.bounds
            scroll.contentView.scroll(to: NSPoint(
                x: origin((visible.minX, visible.maxX), (target.minX, target.maxX), (bounds.minX, bounds.maxX)),
                y: origin((visible.minY, visible.maxY), (target.minY, target.maxY), (bounds.minY, bounds.maxY))))
            scroll.reflectScrolledClipView(scroll.contentView)
            let now = scroll.documentVisibleRect.origin
            if abs(now.x - visible.minX) > 1 || abs(now.y - visible.minY) > 1 { moved = true }
            next = scroll.enclosingScrollView
        }
        return moved
    }
}
