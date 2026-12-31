import AppKit
import XCTest
@testable import ElinkAIBridge

final class AppMenuTests: XCTestCase {
    override func setUp() {
        super.setUp()
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        addTeardownBlock { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }
        AppLanguage.current = .english
    }

    func testMenuStructureAndEditResponderChain() throws {
        let main = AppMenu.makeMainMenu(target: self)
        XCTAssertEqual(main.items.map(\.title), ["Elink AI", "File", "Edit", "View", "Window", "Help"])
        XCTAssertEqual(main.items.compactMap { $0.submenu?.title }, main.items.map(\.title))
        let edit = try XCTUnwrap(main.item(withTitle: "Edit")?.submenu)
        XCTAssertEqual(edit.items.compactMap(\.action).map(NSStringFromSelector),
                       ["undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:"])
        XCTAssertTrue(edit.items.allSatisfy { $0.target == nil })
    }

    func testInstallRegistersWindowAndHelpMenus() throws {
        let app = NSApplication.shared
        let previous = (app.mainMenu, app.windowsMenu, app.helpMenu)
        defer {
            app.mainMenu = previous.0
            app.windowsMenu = previous.1
            app.helpMenu = previous.2
        }
        AppMenu.install(into: app, target: self)
        let main = try XCTUnwrap(app.mainMenu)
        let window = try XCTUnwrap(main.item(withTitle: "Window")?.submenu)
        let help = try XCTUnwrap(main.item(withTitle: "Help")?.submenu)
        XCTAssertTrue(app.windowsMenu === window)
        XCTAssertTrue(app.helpMenu === help)

        AppLanguage.current = .chinese
        AppMenu.install(into: app, target: self)
        let localized = try XCTUnwrap(app.mainMenu)
        let localizedWindow = try XCTUnwrap(localized.item(withTitle: "窗口")?.submenu)
        let localizedHelp = try XCTUnwrap(localized.item(withTitle: "帮助")?.submenu)
        XCTAssertTrue(app.windowsMenu === localizedWindow)
        XCTAssertTrue(app.helpMenu === localizedHelp)
    }

    func testAllShortcutsAreUnique() {
        var bindings = Set<String>()
        func visit(_ menu: NSMenu) {
            for item in menu.items {
                if !item.keyEquivalent.isEmpty {
                    let binding = "\(item.keyEquivalentModifierMask.rawValue)-\(item.keyEquivalent)"
                    XCTAssertTrue(bindings.insert(binding).inserted, "重复快捷键 \(binding) · \(item.title)")
                }
                if let submenu = item.submenu { visit(submenu) }
            }
        }
        visit(AppMenu.makeMainMenu(target: self))
    }

    func testCommandBindingsAndTargets() throws {
        let main = AppMenu.makeMainMenu(target: self)
        let items = main.items.flatMap { $0.submenu?.items ?? [] }
        func binding(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) throws -> NSMenuItem {
            try XCTUnwrap(items.first { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers },
                          "缺少快捷键 \(modifiers) + \(key)")
        }

        let custom: [(String, NSEvent.ModifierFlags, Selector)] = [
            (",", .command, #selector(AppMenuActions.openSettings(_:))),
            ("q", .command, #selector(AppMenuActions.quitApplication(_:))),
            ("r", .command, #selector(AppMenuActions.refreshUsage(_:))),
            ("r", [.shift, .command], #selector(AppMenuActions.openReceipt(_:))),
            ("0", .command, #selector(AppMenuActions.showMainWindow(_:))),
            ("l", [.shift, .command], #selector(AppMenuActions.openLogFile(_:))),
        ]
        for (key, modifiers, action) in custom {
            let item = try binding(key, modifiers)
            XCTAssertEqual(item.action, action)
            XCTAssertTrue(item.target === self)
        }
        let standard: [(String, NSEvent.ModifierFlags, Selector)] = [
            ("h", .command, #selector(NSApplication.hide(_:))),
            ("h", [.option, .command], #selector(NSApplication.hideOtherApplications(_:))),
            ("w", .command, #selector(NSWindow.performClose(_:))),
            ("m", .command, #selector(NSWindow.performMiniaturize(_:))),
            ("s", [.control, .command], #selector(NSSplitViewController.toggleSidebar(_:))),
            ("f", [.control, .command], #selector(NSWindow.toggleFullScreen(_:))),
        ]
        for (key, modifiers, action) in standard {
            let item = try binding(key, modifiers)
            XCTAssertEqual(item.action, action)
            XCTAssertNil(item.target)
        }
        XCTAssertFalse(items.contains { $0.keyEquivalent == "n" && $0.keyEquivalentModifierMask == .command })
        XCTAssertEqual(WorkspaceSection.workspaceCases, [.overview, .usage, .sessions, .receipt, .mesh, .vps, .screen, .workflow])
        XCTAssertEqual(WorkspaceSection.allCases, WorkspaceSection.workspaceCases + [.settings])
        for (index, section) in WorkspaceSection.workspaceCases.enumerated() {
            let item = try binding(String(index + 1))
            XCTAssertEqual(item.action, #selector(AppMenuActions.selectWorkspaceSection(_:)))
            XCTAssertEqual(item.representedObject as? String, section.rawValue)
            XCTAssertTrue(item.target === self)
        }
    }

    func testTitlesFollowAppLanguage() {
        AppLanguage.current = .chinese
        let chinese = AppMenu.makeMainMenu(target: nil)
        XCTAssertEqual(chinese.item(withTitle: "视图")?.submenu?.item(withTitle: "工作流")?.keyEquivalent, "8")
        XCTAssertEqual(chinese.items.map(\.title), ["Elink AI", "文件", "编辑", "视图", "窗口", "帮助"])
        XCTAssertEqual(chinese.items.compactMap { $0.submenu?.items.first?.title },
                       ["关于 Elink AI", "打开对账单", "撤销", "总览", "最小化", "打开日志文件"])
        XCTAssertEqual(AppMenu.makeStatusItemContextMenu(target: nil).items.map(\.title),
                       ["打开主窗口", "设置…", "立即刷新用量", "", "退出 Elink AI"])
        AppLanguage.current = .english
        let english = AppMenu.makeMainMenu(target: nil)
        XCTAssertEqual(english.item(withTitle: "View")?.submenu?.item(withTitle: "Workflows")?.keyEquivalent, "8")
        XCTAssertEqual(english.items.compactMap { $0.submenu?.items.first?.title },
                       ["About Elink AI", "Open Receipt", "Undo", "Overview", "Minimize", "Open Log File"])
    }

    func testStatusMenuRoutesToTarget() {
        let menu = AppMenu.makeStatusItemContextMenu(target: self)
        XCTAssertEqual(menu.items.map(\.title), ["Open Main Window", "Settings…", "Refresh Usage", "", "Quit Elink AI"])
        XCTAssertTrue(menu.items[3].isSeparatorItem)
        let commands = menu.items.filter { !$0.isSeparatorItem }
        XCTAssertTrue(commands.allSatisfy { $0.target === self })
        XCTAssertEqual(commands.compactMap(\.action), [
            #selector(AppMenuActions.showMainWindow(_:)), #selector(AppMenuActions.openSettings(_:)),
            #selector(AppMenuActions.refreshUsage(_:)), #selector(AppMenuActions.quitApplication(_:)),
        ])
    }
}
