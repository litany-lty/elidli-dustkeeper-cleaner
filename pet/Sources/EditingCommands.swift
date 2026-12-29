import AppKit

/// An accessory app has no storyboard Edit menu. Use standard, untargeted
/// Cocoa actions so the current field editor owns validation, secure-text
/// restrictions and undo. No event monitor or pasteboard access is needed.
enum EditingCommands {
    static func install(in app: NSApplication) {
        let main = app.mainMenu ?? NSMenu()
        if main.items.contains(where: { $0.submenu?.items.contains(where: {
            $0.action == #selector(NSText.paste(_:)) && $0.keyEquivalent == "v"
        }) == true }) { return }

        if main.items.isEmpty {
            let title = ProcessInfo.processInfo.processName
            main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = NSMenu(title: title)
        }
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
            .keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(withTitle: edit.title, action: nil, keyEquivalent: "").submenu = edit
        if app.mainMenu == nil { app.mainMenu = main }
    }
}
