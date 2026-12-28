import Foundation

/// 历史列表显示的标题。归档仍保留原标题，这里只整理由首条提问生成的标题。
enum HistoryTitle {
    /// 技能名须含冒号或连字符，避免误删 `/tmp` 这类路径。
    private static let skill = #"^[$/][a-z][a-z0-9_]*[:-][a-z0-9:_-]*(?=\s|$)"#
    /// `用户 in 目录 at 主机` 或 `目录 on <分支图标> 分支`。主机名后跟着别的文字，或后面含汉字时，提问可能写在同一行，整行保留。
    private static let prompt = #"^[\x21-\x7e]+ (in \S+ at [\x21-\x7e]+( (on \p{Co}|via |took )\P{Han}*)?|on \p{Co}\P{Han}*)$"#
    private static let arrow = #"^[➜❯](\s+|$)"#

    static func display(_ title: String, opening: String?) -> String {
        guard let opening, isDerived(title, from: opening) else { return clean(title) ?? title }
        var lines = opening.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var changed = false
        while let first = lines.first, let range = first.range(of: skill, options: .regularExpression) {
            changed = true
            replaceFirst(&lines, with: first[range.upperBound...])
        }
        if lines.count > 1, matches(lines[0], prompt), matches(lines[1], arrow) {
            changed = true
            lines.removeFirst()
        }
        if let first = lines.first, let range = first.range(of: arrow, options: .regularExpression) {
            changed = true
            replaceFirst(&lines, with: first[range.upperBound...])
        }
        guard changed, let text = clean(lines.joined(separator: " ")) else { return clean(title) ?? title }
        return text.count > 120 ? text.prefix(120) + "…" : text
    }

    private static func isDerived(_ title: String, from opening: String) -> Bool {
        var title = flat(title)
        for ending in ["...", "…"] where title.hasSuffix(ending) { title.removeLast(ending.count) }
        // Codex 会把整条提问存成标题，可能比读到的开头还长。
        title = flat(String(title.prefix(500)))
        return !title.isEmpty && flat(opening).hasPrefix(title)
    }

    private static func replaceFirst(_ lines: inout [String], with rest: Substring) {
        let rest = rest.trimmingCharacters(in: .whitespaces)
        if rest.isEmpty { lines.removeFirst() } else { lines[0] = rest }
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// 去掉只有终端图标字体才有的私用区字符。
    private static func clean(_ text: String) -> String? {
        guard text.unicodeScalars.contains(where: { $0.properties.generalCategory == .privateUse }) else {
            return text.isEmpty ? nil : text
        }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.filter { $0.properties.generalCategory != .privateUse })
        let result = flat(String(scalars))
        return result.isEmpty ? nil : result
    }

    private static func flat(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
