import AppKit

/// 主菜单和仅有面板的场景共用这组快捷键，由第一响应者处理编辑操作。
enum EditMenu {
    /// 单独安装编辑菜单时不添加任何应用级命令。
    static func install(into app: NSApplication) {
        let main = NSMenu()
        let item = NSMenuItem()
        item.submenu = makeEditMenu()
        main.addItem(item)
        app.mainMenu = main
    }

    static func makeEditMenu() -> NSMenu {
        let menu = NSMenu(title: tr("编辑", "Edit"))
        let entries: [(String, Selector, String, NSEvent.ModifierFlags)] = [
            (tr("撤销", "Undo"), Selector(("undo:")), "z", .command),
            (tr("重做", "Redo"), Selector(("redo:")), "z", [.command, .shift]),
            (tr("剪切", "Cut"), #selector(NSText.cut(_:)), "x", .command),
            (tr("拷贝", "Copy"), #selector(NSText.copy(_:)), "c", .command),
            (tr("粘贴", "Paste"), #selector(NSText.paste(_:)), "v", .command),
            (tr("全选", "Select All"), #selector(NSText.selectAll(_:)), "a", .command),
        ]
        for (title, action, key, modifiers) in entries {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            menu.addItem(item)
        }
        return menu
    }
}
