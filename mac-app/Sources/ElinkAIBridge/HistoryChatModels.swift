import Foundation

struct HistoryChatModel: Equatable, Identifiable {
    let id: String
    let name: String
}

extension HistoryChatCLI {
    /// 本机可选的模型。Claude 没有列表命令，用 `--model` 支持的别名。
    func models(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [HistoryChatModel] {
        switch self {
        case .claude:
            return ["Fable", "Opus", "Sonnet", "Haiku"].map { HistoryChatModel(id: $0.lowercased(), name: $0) }
        case .codex:
            let cache = home.appendingPathComponent(".codex/models_cache.json")
            return (try? Data(contentsOf: cache)).map(Self.codexModels) ?? []
        case .agy, .grok:
            guard let binary = executable(),
                  let output = ProcessDiscovery().run(binary, ["models"], environment: HistoryChatEnvironment.current(),
                                                      timeout: 30) else { return [] }
            return self == .agy ? Self.agyModels(output) : Self.grokModels(output)
        }
    }

    static func codexModels(_ data: Data) -> [HistoryChatModel] {
        guard let rows = (try? HistoryExtractors.object(data))?["models"] as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard row["visibility"] as? String == "list", let id = row["slug"] as? String, validID(id) else { return nil }
            return HistoryChatModel(id: id, name: row["display_name"] as? String ?? id)
        }
    }

    // 每行为“标识\t名称”。
    static func agyModels(_ output: String) -> [HistoryChatModel] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, validID(parts[0]) else { return nil }
            return HistoryChatModel(id: parts[0], name: parts[1])
        }
    }

    // 列表项形如“  - grok-4.6”或“  * grok-4.7 (default)”；名为 default 的项等同于不指定。
    static func grokModels(_ output: String) -> [HistoryChatModel] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count >= 2, ["-", "*"].contains(parts[0]), validID(parts[1]), parts[1] != "default" else { return nil }
            return HistoryChatModel(id: parts[1], name: parts[1])
        }
    }
}
