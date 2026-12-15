import AppKit

@objc protocol AppMenuActions: AnyObject {
    func checkForUpdates(_ sender: Any?)
    func openSettings(_ sender: Any?)
    func quitApplication(_ sender: Any?)
    func newMainWindow(_ sender: Any?)
    func openReceipt(_ sender: Any?)
    func refreshUsage(_ sender: Any?)
    func selectWorkspaceSection(_ sender: NSMenuItem?)
    func showMainWindow(_ sender: Any?)
    func openLogFile(_ sender: Any?)
    func openGitHub(_ sender: Any?)
}

enum AppMenu {
    static func install(into app: NSApplication, target: AnyObject?) {
        let menus = makeMenus(target: target)
        app.mainMenu = menus.main
        app.windowsMenu = menus.windows
        app.helpMenu = menus.help
    }

    static func makeMainMenu(target: AnyObject?) -> NSMenu {
        makeMenus(target: target).main
    }

    private static func makeMenus(target: AnyObject?) -> (main: NSMenu, windows: NSMenu, help: NSMenu) {
        let app = NSMenu(title: "Elink AI")
        app.addCommand(tr("关于 Elink AI", "About Elink AI"),
                       #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        app.addCommand(tr("检查更新…", "Check for Updates…"), #selector(AppMenuActions.checkForUpdates(_:)), target)
        app.addItem(.separator())
        app.addCommand(tr("设置…", "Settings…"), #selector(AppMenuActions.openSettings(_:)), target, key: ",")
        app.addItem(.separator())
        app.addCommand(tr("隐藏 Elink AI", "Hide Elink AI"), #selector(NSApplication.hide(_:)), key: "h")
        app.addCommand(tr("隐藏其他", "Hide Others"), #selector(NSApplication.hideOtherApplications(_:)),
                       key: "h", modifiers: [.option, .command])
        app.addCommand(tr("全部显示", "Show All"), #selector(NSApplication.unhideAllApplications(_:)))
        app.addItem(.separator())
        app.addCommand(tr("退出 Elink AI", "Quit Elink AI"), #selector(AppMenuActions.quitApplication(_:)), target, key: "q")

        let file = NSMenu(title: tr("文件", "File"))
        file.addCommand(tr("新建主窗口", "New Main Window"), #selector(AppMenuActions.newMainWindow(_:)), target, key: "n")
        file.addCommand(tr("打开对账单", "Open Receipt"), #selector(AppMenuActions.openReceipt(_:)), target,
                        key: "r", modifiers: [.shift, .command])
        file.addCommand(tr("刷新用量", "Refresh Usage"), #selector(AppMenuActions.refreshUsage(_:)), target, key: "r")
        file.addItem(.separator())
        file.addCommand(tr("关闭窗口", "Close Window"), #selector(NSWindow.performClose(_:)), key: "w")

        let view = NSMenu(title: tr("视图", "View"))
        for (index, section) in WorkspaceSection.allCases.enumerated() {
            let item = view.addCommand(title(for: section), #selector(AppMenuActions.selectWorkspaceSection(_:)),
                                       target, key: String(index + 1))
            item.representedObject = section.rawValue
        }
        view.addItem(.separator())
        view.addCommand(tr("切换侧栏", "Toggle Sidebar"), #selector(NSSplitViewController.toggleSidebar(_:)),
                        key: "s", modifiers: [.control, .command])
        view.addCommand(tr("进入全屏", "Enter Full Screen"), #selector(NSWindow.toggleFullScreen(_:)),
                        key: "f", modifiers: [.control, .command])

        let window = NSMenu(title: tr("窗口", "Window"))
        window.addCommand(tr("最小化", "Minimize"), #selector(NSWindow.performMiniaturize(_:)), key: "m")
        window.addCommand(tr("缩放", "Zoom"), #selector(NSWindow.performZoom(_:)))
        window.addItem(.separator())
        window.addCommand(tr("显示主窗口", "Show Main Window"), #selector(AppMenuActions.showMainWindow(_:)), target, key: "0")
        window.addCommand(tr("前置全部窗口", "Bring All to Front"), #selector(NSApplication.arrangeInFront(_:)))

        let help = NSMenu(title: tr("帮助", "Help"))
        help.addCommand(tr("打开日志文件", "Open Log File"), #selector(AppMenuActions.openLogFile(_:)), target,
                        key: "l", modifiers: [.shift, .command])
        help.addCommand(tr("在 GitHub 查看", "View on GitHub"), #selector(AppMenuActions.openGitHub(_:)), target)

        let main = NSMenu()
        for menu in [app, file, EditMenu.makeEditMenu(), view, window, help] {
            let item = main.addItem(withTitle: menu.title, action: nil, keyEquivalent: "")
            item.submenu = menu
        }
        return (main, window, help)
    }

    static func makeStatusItemContextMenu(target: AnyObject?) -> NSMenu {
        let menu = NSMenu()
        menu.addCommand(tr("打开主窗口", "Open Main Window"), #selector(AppMenuActions.showMainWindow(_:)), target)
        menu.addCommand(tr("设置…", "Settings…"), #selector(AppMenuActions.openSettings(_:)), target, key: ",")
        menu.addCommand(tr("立即刷新用量", "Refresh Usage"), #selector(AppMenuActions.refreshUsage(_:)), target)
        menu.addItem(.separator())
        menu.addCommand(tr("退出 Elink AI", "Quit Elink AI"), #selector(AppMenuActions.quitApplication(_:)), target)
        return menu
    }

    private static func title(for section: WorkspaceSection) -> String {
        switch section {
        case .overview: return tr("总览", "Overview")
        case .usage: return tr("用量统计", "Usage")
        case .sessions: return tr("Agent 会话", "Agent Sessions")
        case .receipt: return tr("对账单", "Receipt")
        case .mesh: return tr("Nebula 网络", "Nebula Overlay")
        case .vps: return tr("服务器", "Servers")
        case .screen: return tr("电子纸屏幕", "E-Paper Screen")
        }
    }
}

private extension NSMenu {
    @discardableResult
    func addCommand(_ title: String, _ action: Selector, _ target: AnyObject? = nil,
                    key: String = "", modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = addItem(withTitle: title, action: action, keyEquivalent: key)
        item.target = target
        item.keyEquivalentModifierMask = modifiers
        return item
    }
}
