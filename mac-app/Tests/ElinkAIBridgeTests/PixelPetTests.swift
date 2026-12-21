import AppKit
import SwiftUI
import XCTest
@testable import ElinkAIBridge

final class PixelPetTests: XCTestCase {
    private static let originalClaudeArt = [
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
    ]

    private static let originalCodexArt = [
        ".##........##.",
        ".#E#......#E#.",
        ".############.",
        "##############",
        "##############",
        "##############",
        ".############.",
        "..###....###..",
    ]

    private static let originalGeminiArt = [
        "......##......",
        ".....####.....",
        "....######....",
        "..##########..",
        "##############",
        "..##########..",
        "....######....",
        ".....####.....",
        "......##......",
    ]

    private func isolatedDefaults() -> UserDefaults {
        let suite = "PixelPetTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testEveryProviderHasFourUniqueOptionsWithBilingualNames() {
        let previousLanguage = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        addTeardownBlock { UserDefaults.standard.set(previousLanguage, forKey: AppLanguage.defaultsKey) }

        for provider in MascotProvider.allCases {
            let options = PixelPet.options(for: provider)
            XCTAssertEqual(options.count, 4, "\(provider.rawValue) should have 4 mascot options")
            XCTAssertFalse(provider.displayName.isEmpty)
            XCTAssertEqual(provider.defaultsKey, "pixel_pet.\(provider.rawValue)")

            let ids = options.map(\.id)
            XCTAssertEqual(Set(ids).count, 4, "\(provider.rawValue) option IDs must be unique")
            for option in options {
                XCTAssertFalse(option.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                XCTAssertFalse(option.nameZH.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                XCTAssertFalse(option.nameEN.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                AppLanguage.current = .chinese
                XCTAssertEqual(option.label, option.nameZH)
                AppLanguage.current = .english
                XCTAssertEqual(option.label, option.nameEN)
            }
        }
    }

    func testAllPixelGridsAreValidRectangles() {
        let allowed = Set<Character>([".", "#", "E"])
        for provider in MascotProvider.allCases {
            let options = PixelPet.options(for: provider)
            XCTAssertEqual(Set(options.map(\.art)).count, 4, "\(provider.rawValue) arts must be visually distinct")

            for option in options {
                let art = option.art
                XCTAssertGreaterThanOrEqual(art.count, 6, "\(provider.rawValue).\(option.id) height < 6")
                let width = art.first?.count ?? 0
                XCTAssertGreaterThanOrEqual(width, 8, "\(provider.rawValue).\(option.id) width < 8")
                var bodyPixels = 0
                for (rowIndex, row) in art.enumerated() {
                    XCTAssertEqual(row.count, width,
                                   "\(provider.rawValue).\(option.id) row \(rowIndex) width mismatch")
                    for ch in row {
                        XCTAssertTrue(allowed.contains(ch),
                                      "\(provider.rawValue).\(option.id) has invalid char '\(ch)'")
                        if ch == "#" { bodyPixels += 1 }
                    }
                }
                XCTAssertGreaterThan(bodyPixels, 0, "\(provider.rawValue).\(option.id) must contain '#'")
            }
        }
    }

    func testDefaultOptionsPreserveOriginalArtwork() {
        XCTAssertEqual(PixelPet.defaultOption(for: .claude).id, "clawd")
        XCTAssertEqual(PixelPet.defaultOption(for: .claude).art, Self.originalClaudeArt)

        XCTAssertEqual(PixelPet.defaultOption(for: .codex).id, "froge")
        XCTAssertEqual(PixelPet.defaultOption(for: .codex).art, Self.originalCodexArt)

        XCTAssertEqual(PixelPet.defaultOption(for: .gemini).id, "star")
        XCTAssertEqual(PixelPet.defaultOption(for: .gemini).art, Self.originalGeminiArt)
    }

    func testPersistenceRoundTripAndFallback() {
        let defaults = isolatedDefaults()

        for provider in MascotProvider.allCases {
            let defaultOpt = PixelPet.defaultOption(for: provider)
            XCTAssertEqual(PixelPet.selectedID(for: provider, defaults: defaults), defaultOpt.id)
            XCTAssertEqual(PixelPet.art(for: provider, defaults: defaults), defaultOpt.art)

            // Unknown persisted value falls back cleanly to default.
            defaults.set("nonexistent-mascot", forKey: provider.defaultsKey)
            XCTAssertEqual(PixelPet.selectedID(for: provider, defaults: defaults), defaultOpt.id)
            XCTAssertEqual(PixelPet.art(for: provider, defaults: defaults), defaultOpt.art)

            // Valid selection persists and is returned.
            let second = PixelPet.options(for: provider)[1]
            PixelPet.setSelectedID(second.id, for: provider, defaults: defaults)
            XCTAssertEqual(PixelPet.selectedID(for: provider, defaults: defaults), second.id)
            XCTAssertEqual(PixelPet.art(for: provider, defaults: defaults), second.art)

            // Invalid ID is rejected without corrupting the existing valid selection.
            PixelPet.setSelectedID("invalid-id", for: provider, defaults: defaults)
            XCTAssertEqual(PixelPet.selectedID(for: provider, defaults: defaults), second.id)
            XCTAssertEqual(defaults.string(forKey: provider.defaultsKey), second.id)

            // Cross-provider ID is also rejected.
            let otherProvider = MascotProvider.allCases.first { $0 != provider }!
            let otherID = PixelPet.options(for: otherProvider)[1].id
            PixelPet.setSelectedID(otherID, for: provider, defaults: defaults)
            XCTAssertEqual(PixelPet.selectedID(for: provider, defaults: defaults), second.id)
        }
    }

    func testSelectionNormalizationResetAndArtMapping() {
        var selection = PixelPetSelection(claude: "unknown", codex: "bot", gemini: "bad")
        XCTAssertEqual(selection.claude, "clawd")
        XCTAssertEqual(selection.codex, "bot")
        XCTAssertEqual(selection.gemini, "star")
        XCTAssertFalse(selection.isDefault)

        selection[.claude] = "octopus"
        selection[.gemini] = "rocket"
        XCTAssertEqual(selection[.claude], "octopus")
        XCTAssertEqual(selection[.codex], "bot")
        XCTAssertEqual(selection[.gemini], "rocket")

        // Invalid subscript assignment normalizes to provider default.
        selection[.codex] = "not-a-codex-mascot"
        XCTAssertEqual(selection[.codex], "froge")

        // Verify art(for:) across MascotProvider, AgentKind, and provider key strings.
        XCTAssertEqual(selection.art(for: MascotProvider.claude), PixelPet.option(for: .claude, id: "octopus").art)
        XCTAssertEqual(selection.art(for: MascotProvider.codex), PixelPet.option(for: .codex, id: "froge").art)
        XCTAssertEqual(selection.art(for: MascotProvider.gemini), PixelPet.option(for: .gemini, id: "rocket").art)

        XCTAssertEqual(selection.art(for: AgentKind.claude), selection.art(for: MascotProvider.claude))
        XCTAssertEqual(selection.art(for: AgentKind.codex), selection.art(for: MascotProvider.codex))
        XCTAssertEqual(selection.art(for: AgentKind.gemini), selection.art(for: MascotProvider.gemini))

        XCTAssertEqual(selection.art(forProviderKey: "claude"), selection.art(for: MascotProvider.claude))
        XCTAssertEqual(selection.art(forProviderKey: "codex"), selection.art(for: MascotProvider.codex))
        XCTAssertEqual(selection.art(forProviderKey: "gemini"), selection.art(for: MascotProvider.gemini))
        XCTAssertEqual(selection.art(forProviderKey: "GEMINI"), selection.art(for: MascotProvider.gemini))

        // Reset restores defaults and updates isDefault.
        selection.resetToDefaults()
        XCTAssertTrue(selection.isDefault)
        XCTAssertEqual(selection.claude, "clawd")
        XCTAssertEqual(selection.codex, "froge")
        XCTAssertEqual(selection.gemini, "star")

        // Init from UserDefaults reads persisted values.
        let defaults = isolatedDefaults()
        PixelPet.setSelectedID("cat", for: .claude, defaults: defaults)
        PixelPet.setSelectedID("owl", for: .codex, defaults: defaults)
        PixelPet.setSelectedID("ufo", for: .gemini, defaults: defaults)
        let loaded = PixelPetSelection(defaults: defaults)
        XCTAssertEqual(loaded, PixelPetSelection(claude: "cat", codex: "owl", gemini: "ufo"))
    }

    func testLegacyStaticAccessorsReflectStandardDefaults() {
        let saved = MascotProvider.allCases.map { ($0, UserDefaults.standard.object(forKey: $0.defaultsKey)) }
        addTeardownBlock {
            for (provider, value) in saved {
                UserDefaults.standard.set(value, forKey: provider.defaultsKey)
            }
        }

        PixelPet.setSelectedID("spark", for: .claude)
        PixelPet.setSelectedID("ghost", for: .codex)
        PixelPet.setSelectedID("fox", for: .gemini)

        XCTAssertEqual(PixelPet.claude, PixelPet.option(for: .claude, id: "spark").art)
        XCTAssertEqual(PixelPet.codex, PixelPet.option(for: .codex, id: "ghost").art)
        XCTAssertEqual(PixelPet.gemini, PixelPet.option(for: .gemini, id: "fox").art)
        XCTAssertEqual(AgentKind.claude.pet, PixelPet.claude)
        XCTAssertEqual(AgentKind.codex.pet, PixelPet.codex)
        XCTAssertEqual(AgentKind.gemini.pet, PixelPet.gemini)
    }

    @MainActor
    func testGeneralSettingsMascotPickerFitsOffscreenInBothLanguages() throws {
        let previousLanguage = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        addTeardownBlock { UserDefaults.standard.set(previousLanguage, forKey: AppLanguage.defaultsKey) }

        let store = UsageStore(path: ":memory:")
        let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "local", nodeName: "Test Mac", clusterID: nil, clusterSecret: nil, timezone: nil
        ))

        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            for selection in [PixelPetSelection(claude: "clawd", codex: "froge", gemini: "star"),
                              PixelPetSelection(claude: "octopus", codex: "bot", gemini: "rocket")] {
                let model = PanelModel()
                model.language = language
                model.mascots = selection
                let view = SettingsView(
                    model: model,
                    operations: AsyncOperationStore(),
                    windowModel: SettingsWindowModel(section: .general),
                    updater: UpdateChecker(currentVersion: "0.1.31"),
                    cluster: cluster,
                    mesh: MeshMonitor(store: store, lighthouseURL: nil)
                )

                for size in [NSSize(width: 586, height: 640), NSSize(width: 720, height: 760)] {
                    let host = NSHostingView(rootView: view)
                    host.frame = NSRect(origin: .zero, size: size)
                    host.layoutSubtreeIfNeeded()

                    let scroll = try XCTUnwrap(host.descendants.compactMap { $0 as? NSScrollView }.first)
                    let document = try XCTUnwrap(scroll.documentView)
                    XCTAssertGreaterThan(scroll.frame.height, 0, "\(language.rawValue) \(size)")
                    XCTAssertLessThanOrEqual(document.frame.width, scroll.contentSize.width,
                                             "General settings overflowed width in \(language.rawValue) at \(size)")
                    for control in host.descendants where control is NSControl || control is NSScrollView {
                        let frame = host.convert(control.bounds, from: control)
                        XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(language.rawValue) \(size)")
                        XCTAssertLessThanOrEqual(frame.maxX, size.width, "\(language.rawValue) \(size)")
                    }
                }
            }
        }
    }

    @MainActor
    func testRegularUsageStatsViewRendersSelectedMascotAndChangesOnSwitch() throws {
        let previousLanguage = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        addTeardownBlock { UserDefaults.standard.set(previousLanguage, forKey: AppLanguage.defaultsKey) }
        AppLanguage.current = .english

        let store = UsageStore(path: ":memory:")
        let theme = PanelTheme(.light)
        let accent = PanelTheme.claudeColor(dark: false)
        let nodes = ["local", "remote"].map { ClusterNodeRecord(nodeID: $0, name: $0) }

        func renderPNG(art: [String], size: NSSize) throws -> Data {
            let view = UsageStatsView(
                provider: "claude",
                title: "Claude",
                pet: art,
                accent: accent,
                theme: theme,
                clusterNodes: nodes,
                store: store,
                layout: .regular,
                language: .english,
                onBack: {}
            )
            let host = NSHostingView(rootView: view)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            defer { window.contentView = nil }
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()

            XCTAssertLessThanOrEqual(host.fittingSize.width, size.width, "Regular usage view overflowed \(size)")
            for control in host.descendants where control is NSControl || control is NSScrollView {
                let frame = host.convert(control.bounds, from: control)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "Control clipped on leading edge at \(size)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "Control overflowed trailing edge at \(size)")
            }

            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            XCTAssertGreaterThan(rep.pixelsWide, 0)
            XCTAssertGreaterThan(rep.pixelsHigh, 0)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertFalse(png.isEmpty)
            return png
        }

        let clawdArt = PixelPet.option(for: .claude, id: "clawd").art
        let catArt = PixelPet.option(for: .claude, id: "cat").art

        for size in [NSSize(width: 586, height: 480), NSSize(width: 640, height: 480)] {
            let clawdBaseline = try renderPNG(art: clawdArt, size: size)
            let clawdRepeat = try renderPNG(art: clawdArt, size: size)
            let catRendered = try renderPNG(art: catArt, size: size)

            XCTAssertEqual(clawdBaseline, clawdRepeat, "Same mascot should render deterministically at \(size)")
            XCTAssertNotEqual(clawdBaseline, catRendered,
                              "Switching mascot in regular UsageStatsView must change rendered pixels at \(size)")
        }
    }
}
