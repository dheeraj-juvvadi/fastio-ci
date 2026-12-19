import AppKit
import SwiftUI

/// The closed control is a normal keyboard-accessible button. AppKit only
/// creates menu items when a user opens it. This avoids building two complete
/// pop-up menus, including their key equivalents, during the first layout.
struct LiveTVSourceMenu: NSViewRepresentable {
    struct Entry {
        let title: String
        var selected = false
        var destructive = false
        let perform: @MainActor () -> Void
    }

    let title: String
    let entries: @MainActor () -> [Entry]

    func makeNSView(context: Context) -> MenuButton {
        let button = MenuButton()
        button.isBordered = false
        button.font = .systemFont(ofSize: 13)
        button.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        button.imagePosition = .imageTrailing
        button.contentTintColor = NSColor(Theme.ink)
        button.setAccessibilityRole(.menuButton)
        button.target = button
        button.action = #selector(MenuButton.showMenu)
        return button
    }

    func updateNSView(_ button: MenuButton, context: Context) {
        if button.title != title {
            button.title = title
            button.setAccessibilityLabel(title)
        }
        button.isEnabled = context.environment.isEnabled
        button.entries = entries
    }

    final class MenuButton: NSButton {
        var entries: @MainActor () -> [Entry] = { [] }

        func makeMenu() -> NSMenu {
            let menu = NSMenu(title: title)
            for entry in entries() {
                let item = menu.addItem(withTitle: entry.title, action: #selector(choose(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry
                if entry.selected { item.state = .on }
                if entry.destructive {
                    item.attributedTitle = NSAttributedString(string: entry.title, attributes: [.foregroundColor: NSColor.systemRed])
                }
            }
            return menu
        }

        @objc func showMenu() {
            guard isEnabled else { return }
            let point = NSPoint(x: bounds.minX, y: isFlipped ? bounds.maxY + 4 : bounds.minY - 4)
            makeMenu().popUp(positioning: nil, at: point, in: self)
        }

        override func accessibilityPerformShowMenu() -> Bool {
            guard isEnabled else { return false }
            showMenu()
            return true
        }

        @objc private func choose(_ item: NSMenuItem) {
            guard isEnabled, let entry = item.representedObject as? Entry else { return }
            entry.perform()
        }
    }
}
