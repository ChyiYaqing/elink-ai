import AppKit
import SwiftUI
import XCTest
@testable import ElinkAIBridge

final class ThemeTests: XCTestCase {
    func testThemeSelectionPersistsAndFallsBackToGraphite() {
        let previous = UserDefaults.standard.object(forKey: AppTheme.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppTheme.defaultsKey) }
        XCTAssertEqual(AppTheme.allCases, [.graphite, .washi, .violet])
        UserDefaults.standard.removeObject(forKey: AppTheme.defaultsKey)
        XCTAssertEqual(AppTheme.current, .graphite)

        for theme in AppTheme.allCases {
            AppTheme.current = theme
            XCTAssertEqual(AppTheme.current, theme)
        }

        // 降级安装或手改 plist 都可能留下一个已经不存在的主题名，
        // 这时候要回到默认主题而不是让面板没有颜色
        UserDefaults.standard.set("no-such-theme", forKey: AppTheme.defaultsKey)
        XCTAssertEqual(AppTheme.current, .graphite)
    }

    /// 新增主题只需实现 PanelPaletteSpec，不改任何视图——代价是没人替我们检查
    /// 新色板是不是填全了。渐变缺停靠点会画成空白，设备色撞色会让两台机器看着像一台。
    func testEveryThemeProvidesACompletePaletteInBothSchemes() {
        for theme in AppTheme.allCases {
            for dark in [false, true] {
                let palette = theme.palette(dark: dark)
                let label = "\(theme.rawValue) dark=\(dark)"

                XCTAssertGreaterThanOrEqual(palette.backgroundStops.count, 2, "\(label) 面板底渐变")
                XCTAssertGreaterThanOrEqual(palette.cardStops.count, 2, "\(label) 卡片渐变")
                XCTAssertGreaterThanOrEqual(palette.accentStops.count, 2, "\(label) 强调渐变")
                XCTAssertEqual(Set(palette.devicePalette).count, palette.devicePalette.count,
                               "\(label) 设备色位不能重复")

                // 三个状态色互相撞了，「健康 / 告警 / 超限」在徽章上就只剩文字能区分
                XCTAssertEqual(
                    Set([palette.statusHealthy, palette.statusWarning,
                         palette.statusCritical, palette.statusInfo]).count, 4,
                    "\(label) 状态色必须两两不同")
            }
        }
    }

    func testDesktopColorsAndSolidAccents() {
        for dark in [false, true] {
            for theme in AppTheme.allCases {
                let palette = theme.palette(dark: dark)
                let panel = PanelTheme(dark ? .dark : .light, theme)
                XCTAssertEqual(panel.sidebarBackground, palette.sidebarBackground)
                XCTAssertEqual(panel.controlHoverFill, panel.textPrimary.opacity(dark ? 0.08 : 0.05))
                XCTAssertEqual(panel.selectionForeground, dark || theme == .washi ? panel.textPrimary : panel.controlAccent)
                XCTAssertNotEqual(panel.selectionFill, panel.sidebarBackground)
                if theme != .washi {
                    XCTAssertEqual(panel.selectionFill, panel.controlAccent.opacity(dark ? 0.22 : 0.11))
                    XCTAssertEqual(palette.accentStops, [panel.segmentedTint, panel.segmentedTint])
                    XCTAssertEqual(panel.accentForeground, .white)
                }
            }
            let graphite = AppTheme.graphite.palette(dark: dark)
            XCTAssertEqual(graphite.cardStops, [graphite.glassBackground, graphite.glassBackground])
            for status in [graphite.statusHealthy, graphite.statusWarning, graphite.statusCritical, graphite.statusInfo] {
                for background in graphite.backgroundStops + [graphite.glassBackground] {
                    XCTAssertGreaterThanOrEqual(Self.contrast(status, background), 4.5)
                }
            }
        }
    }

    func testAccentForegroundDiffersFromAccentFill() {
        for theme in AppTheme.allCases {
            for dark in [false, true] {
                let palette = theme.palette(dark: dark)
                for stop in palette.accentStops {
                    XCTAssertNotEqual(palette.accentForeground, stop,
                                      "\(theme.rawValue) dark=\(dark) hover 前景与填色同色")
                }
            }
        }
    }

    /// 分段控件的选中段由 AppKit 画，文字固定是白的——我们只能选填色。
    /// 「和纸墨」深色模式一度想直接复用砂色，那会变成浅底白字。
    func testSegmentedTintCarriesWhiteText() {
        for theme in AppTheme.allCases {
            for dark in [false, true] {
                let ratio = Self.contrast(theme.palette(dark: dark).segmentedTint, .white)
                XCTAssertGreaterThanOrEqual(
                    ratio, 3.0,
                    "\(theme.rawValue) dark=\(dark) 分段控件选中段白字对比只有 \(ratio)")
            }
        }
    }

    @MainActor
    func testCompactMainWindowButtonCarriesWhiteText() {
        for theme in AppTheme.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let panel = PanelTheme(scheme, theme)
                let tint = CompactPopoverView.mainWindowButtonTint(panel)
                XCTAssertEqual(tint, panel.segmentedTint)
                XCTAssertGreaterThanOrEqual(Self.contrast(tint, .white), 3, "\(theme.rawValue) \(scheme)")
            }
        }
    }

    /// 说明文字是最浅的一档，在面板底、卡片和列表外层上都要读得清。
    func testSecondaryAndTertiaryTextStayReadable() {
        func flatten(_ color: Color, over base: Color) -> Color {
            let top = NSColor(color).usingColorSpace(.sRGB)!, bottom = NSColor(base).usingColorSpace(.sRGB)!
            let a = top.alphaComponent
            return Color(red: top.redComponent * a + bottom.redComponent * (1 - a),
                         green: top.greenComponent * a + bottom.greenComponent * (1 - a),
                         blue: top.blueComponent * a + bottom.blueComponent * (1 - a))
        }
        for theme in AppTheme.allCases {
            for dark in [false, true] {
                let palette = theme.palette(dark: dark)
                for base in palette.backgroundStops {
                    let list = flatten(palette.textPrimary.opacity(dark ? 0.03 : 0.035), over: base)
                    // 列表卡片叠在外层上，悬停和选中的底色再叠在卡片上。
                    let cards = [base, list].flatMap { under in
                        (palette.cardStops + [palette.glassBackground]).map { flatten($0, over: under) }
                    }
                    let surfaces = [base, list, palette.sidebarBackground] + cards
                        + cards.flatMap { card in
                            [palette.selectionFill, palette.controlHoverFill].map { flatten($0, over: card) }
                        }
                    // 提问气泡只出现在页面底色和卡片上
                    for surface in [base] + (palette.cardStops + [palette.glassBackground]).map({ flatten($0, over: base) }) {
                        let bubble = flatten(palette.userMessageFill, over: surface)
                        for (name, text) in [("正文", palette.textPrimary), ("时间", palette.textSecondary)] {
                            let ratio = Self.contrast(flatten(text, over: bubble), bubble)
                            XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(theme.rawValue) dark=\(dark) 提问气泡\(name)对比只有 \(ratio)")
                        }
                    }
                    for surface in surfaces {
                        for (name, text) in [("次要", palette.textSecondary), ("说明", palette.textTertiary)] {
                            let ratio = Self.contrast(flatten(text, over: surface), surface)
                            XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(theme.rawValue) dark=\(dark) \(name)文字对比只有 \(ratio)")
                        }
                        // 状态徽章：系统正文色压在状态色浅底上
                        let label = dark ? Color.white.opacity(0.85) : Color.black.opacity(0.85)
                        for (name, color) in [("健康", palette.statusHealthy), ("告警", palette.statusWarning),
                                              ("超限", palette.statusCritical), ("进行中", palette.statusInfo)] {
                            let ratio = {
                                let fill = flatten(color.opacity(StateBadge.tint), over: surface)
                                return Self.contrast(flatten(label, over: fill), fill)
                            }()
                            XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(theme.rawValue) dark=\(dark) \(name)徽章对比只有 \(ratio)")
                        }
                    }
                }
            }
        }
    }

    private static func contrast(_ a: Color, _ b: Color) -> Double {
        func luminance(_ color: Color) -> Double {
            guard let srgb = NSColor(color).usingColorSpace(.sRGB) else { return 0 }
            func channel(_ value: CGFloat) -> Double {
                let v = Double(value)
                return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(srgb.redComponent)
                + 0.7152 * channel(srgb.greenComponent)
                + 0.0722 * channel(srgb.blueComponent)
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    func testSwitchingThemeChangesPanelColors() {
        let washi = PanelTheme(.light, .washi)
        let violet = PanelTheme(.light, .violet)
        XCTAssertNotEqual(washi.textPrimary, violet.textPrimary)
        XCTAssertNotEqual(washi.glassBorder, violet.glassBorder)
        XCTAssertNotEqual(washi.statusHealthy, violet.statusHealthy)
    }

    /// 数据序列色不跟明暗走：同一台设备在浅色和深色面板里必须是
    /// 同一个颜色，否则两块屏幕摆在一起就对不上了。
    func testDeviceColorsAreIdenticalAcrossSchemes() {
        for theme in AppTheme.allCases {
            XCTAssertEqual(theme.palette(dark: false).devicePalette,
                           theme.palette(dark: true).devicePalette, theme.rawValue)
        }
    }
}
