import SwiftUI

enum MascotProvider: String, CaseIterable, Identifiable {
    case claude
    case codex
    case gemini

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        }
    }

    var defaultsKey: String { "pixel_pet.\(rawValue)" }

    func accentColor(dark: Bool) -> Color {
        switch self {
        case .claude: return PanelTheme.claudeColor(dark: dark)
        case .codex: return PanelTheme.codexColor(dark: dark)
        case .gemini: return PanelTheme.geminiColor(dark: dark)
        }
    }
}

struct PixelPetOption: Identifiable, Equatable {
    let id: String
    let nameZH: String
    let nameEN: String
    let art: [String]

    var label: String { tr(nameZH, nameEN) }
}

// 像素吉祥物：'#' 为主体色，'E' 为眼睛，'.' 为透明
enum PixelPet {
    private static let claudeOptions: [PixelPetOption] = [
        // Claude Code 的 Clawd 小螃蟹（默认）
        PixelPetOption(id: "clawd", nameZH: "小螃蟹", nameEN: "Clawd", art: [
            "..##########..",
            ".############.",
            ".###E####E###.",
            ".###E####E###.",
            "##############",
            "##############",
            ".############.",
            ".############.",
            "..#.#....#.#..",
            "..#.#....#.#..",
        ]),
        PixelPetOption(id: "octopus", nameZH: "小章鱼", nameEN: "Octopus", art: [
            "....######....",
            "..##########..",
            ".############.",
            ".###E####E###.",
            ".###E####E###.",
            ".############.",
            "..##########..",
            ".##.##..##.##.",
            ".#..#....#..#.",
            "##..##..##..##",
        ]),
        PixelPetOption(id: "cat", nameZH: "小猫", nameEN: "Cat", art: [
            ".#..........#.",
            ".##........##.",
            ".####....####.",
            ".############.",
            "###E######E###",
            "###E######E###",
            "##############",
            ".############.",
            "..##########..",
            "..###....###..",
        ]),
        PixelPetOption(id: "spark", nameZH: "星芒", nameEN: "Burst", art: [
            "......##......",
            ".##...##...##.",
            "..##..##..##..",
            "...########...",
            "##############",
            "...########...",
            "..##..##..##..",
            ".##...##...##.",
            "......##......",
        ]),
    ]

    private static let codexOptions: [PixelPetOption] = [
        // Codex CLI 官方吉祥物 Froge 青蛙（默认）
        PixelPetOption(id: "froge", nameZH: "小青蛙", nameEN: "Froge", art: [
            ".##........##.",
            ".#E#......#E#.",
            ".############.",
            "##############",
            "##############",
            "##############",
            ".############.",
            "..###....###..",
        ]),
        PixelPetOption(id: "bot", nameZH: "机器人", nameEN: "Bot", art: [
            "......##......",
            "......##......",
            "..##########..",
            "####E####E####",
            "####E####E####",
            ".############.",
            "..##########..",
            "....######....",
            "..##########..",
            "..##......##..",
        ]),
        PixelPetOption(id: "ghost", nameZH: "小幽灵", nameEN: "Ghost", art: [
            "....######....",
            "..##########..",
            ".############.",
            ".###E####E###.",
            ".###E####E###.",
            "##############",
            "##############",
            "##############",
            "###..####..###",
            "##....##....##",
        ]),
        PixelPetOption(id: "owl", nameZH: "猫头鹰", nameEN: "Owl", art: [
            "..##......##..",
            "..##########..",
            ".############.",
            ".##EE####EE##.",
            ".##EE####EE##.",
            ".#####..#####.",
            "..##########..",
            "..##########..",
            "...########...",
            "...##....##...",
        ]),
    ]

    private static let geminiOptions: [PixelPetOption] = [
        // Gemini CLI 四角星徽标（默认）
        PixelPetOption(id: "star", nameZH: "四角星", nameEN: "Star", art: [
            "......##......",
            ".....####.....",
            "....######....",
            "..##########..",
            "##############",
            "..##########..",
            "....######....",
            ".....####.....",
            "......##......",
        ]),
        PixelPetOption(id: "rocket", nameZH: "火箭", nameEN: "Rocket", art: [
            "......##......",
            ".....####.....",
            "....######....",
            "....##EE##....",
            "....##EE##....",
            "...########...",
            "..##########..",
            ".##.######.##.",
            ".##..####..##.",
            "......##......",
        ]),
        PixelPetOption(id: "ufo", nameZH: "飞碟", nameEN: "UFO", art: [
            "....######....",
            "...########...",
            "...########...",
            ".############.",
            "##E###EE###E##",
            ".############.",
            "...########...",
            "...##....##...",
            "..##......##..",
        ]),
        PixelPetOption(id: "fox", nameZH: "小狐狸", nameEN: "Fox", art: [
            ".#..........#.",
            ".##........##.",
            ".###......###.",
            ".############.",
            "###E######E###",
            "###E######E###",
            ".############.",
            "..##########..",
            "....######....",
            "......##......",
        ]),
    ]

    static func options(for provider: MascotProvider) -> [PixelPetOption] {
        switch provider {
        case .claude: return claudeOptions
        case .codex: return codexOptions
        case .gemini: return geminiOptions
        }
    }

    static func defaultOption(for provider: MascotProvider) -> PixelPetOption {
        options(for: provider)[0]
    }

    static func option(for provider: MascotProvider, id: String?) -> PixelPetOption {
        guard let id, let match = options(for: provider).first(where: { $0.id == id }) else {
            return defaultOption(for: provider)
        }
        return match
    }

    static func selectedID(for provider: MascotProvider, defaults: UserDefaults = .standard) -> String {
        option(for: provider, id: defaults.string(forKey: provider.defaultsKey)).id
    }

    static func setSelectedID(_ id: String, for provider: MascotProvider, defaults: UserDefaults = .standard) {
        guard options(for: provider).contains(where: { $0.id == id }) else { return }
        defaults.set(id, forKey: provider.defaultsKey)
    }

    static func art(for provider: MascotProvider, id: String? = nil, defaults: UserDefaults = .standard) -> [String] {
        let resolvedID = id ?? selectedID(for: provider, defaults: defaults)
        return option(for: provider, id: resolvedID).art
    }

    static var claude: [String] { art(for: .claude) }
    static var codex: [String] { art(for: .codex) }
    static var gemini: [String] { art(for: .gemini) }
    /// Grok 的斜杠圆环，暂不提供其他形象。
    static let grok = [
        "............##",
        "....#####..##.",
        "..###...###...",
        ".##.....###...",
        ".##....##.##..",
        ".##...##..##..",
        ".##..##...##..",
        "..###....##...",
        ".###..####....",
        "##............",
    ]
}

struct PixelPetSelection: Equatable {
    var claude: String
    var codex: String
    var gemini: String

    init(defaults: UserDefaults = .standard) {
        claude = PixelPet.selectedID(for: .claude, defaults: defaults)
        codex = PixelPet.selectedID(for: .codex, defaults: defaults)
        gemini = PixelPet.selectedID(for: .gemini, defaults: defaults)
    }

    init(claude: String, codex: String, gemini: String) {
        self.claude = PixelPet.option(for: .claude, id: claude).id
        self.codex = PixelPet.option(for: .codex, id: codex).id
        self.gemini = PixelPet.option(for: .gemini, id: gemini).id
    }

    subscript(_ provider: MascotProvider) -> String {
        get {
            switch provider {
            case .claude: return claude
            case .codex: return codex
            case .gemini: return gemini
            }
        }
        set {
            let normalized = PixelPet.option(for: provider, id: newValue).id
            switch provider {
            case .claude: claude = normalized
            case .codex: codex = normalized
            case .gemini: gemini = normalized
            }
        }
    }

    var isDefault: Bool {
        MascotProvider.allCases.allSatisfy { self[$0] == PixelPet.defaultOption(for: $0).id }
    }

    mutating func resetToDefaults() {
        claude = PixelPet.defaultOption(for: .claude).id
        codex = PixelPet.defaultOption(for: .codex).id
        gemini = PixelPet.defaultOption(for: .gemini).id
    }

    func art(for provider: MascotProvider) -> [String] {
        PixelPet.art(for: provider, id: self[provider])
    }

    func art(for kind: AgentKind) -> [String] {
        switch kind {
        case .claude: return art(for: MascotProvider.claude)
        case .codex: return art(for: MascotProvider.codex)
        case .gemini: return art(for: MascotProvider.gemini)
        case .grok: return PixelPet.grok
        }
    }

    func art(forProviderKey key: String) -> [String] {
        switch key.lowercased() {
        case "codex": return art(for: MascotProvider.codex)
        case "gemini": return art(for: MascotProvider.gemini)
        default: return art(for: MascotProvider.claude)
        }
    }
}

extension AgentKind {
    var pet: [String] {
        switch self {
        case .claude: return PixelPet.claude
        case .codex: return PixelPet.codex
        case .gemini: return PixelPet.gemini
        case .grok: return PixelPet.grok
        }
    }

    func accentColor(dark: Bool) -> Color {
        switch self {
        case .claude: return PanelTheme.claudeColor(dark: dark)
        case .codex: return PanelTheme.codexColor(dark: dark)
        case .gemini: return PanelTheme.geminiColor(dark: dark)
        case .grok: return PanelTheme.grokColor(dark: dark)
        }
    }
}

struct PixelPetView: View {
    let art: [String]
    let color: Color

    var body: some View {
        Canvas { context, size in
            let rows = art.count
            let cols = art.first?.count ?? 1
            let cell = min(size.width / CGFloat(cols), size.height / CGFloat(rows))
            let xOffset = (size.width - cell * CGFloat(cols)) / 2
            let yOffset = (size.height - cell * CGFloat(rows)) / 2
            for (y, row) in art.enumerated() {
                for (x, char) in row.enumerated() {
                    guard char != "." else { continue }
                    let rect = CGRect(x: xOffset + CGFloat(x) * cell,
                                      y: yOffset + CGFloat(y) * cell,
                                      width: cell + 0.4, height: cell + 0.4)
                    let fill = char == "E" ? Color(red: 0.07, green: 0.07, blue: 0.065) : color
                    context.fill(Path(rect), with: .color(fill))
                }
            }
        }
    }
}
