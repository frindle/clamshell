import AppKit

/// The menu bar app has no menus of its own, but AppKit text fields get
/// Cmd-X, C, V and A from the main menu's items, so without one the keys only beep.
enum MainMenu {
    @MainActor static func make() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let menu = NSMenu()
        menu.addItem(NSMenuItem()) // the first item is always the app's own menu
        let item = NSMenuItem()
        item.submenu = edit
        menu.addItem(item)
        return menu
    }
}
