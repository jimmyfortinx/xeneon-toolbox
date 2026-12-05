import AppKit
import UserNotifications

/// The menu bar item. The app has no Dock icon (accessory policy), so this is
/// where you switch the Edge between the Toolbox bar and a plain desktop screen,
/// see whether the panel is connected, and quit.
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let model: ToolboxModel
    /// nil until the first update, so launching without the panel still notifies.
    private var lastEdgePresent: Bool?

    init(model: ToolboxModel) {
        self.model = model
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        refresh()
    }

    /// Call whenever the panel connection or the bar/desktop mode changes.
    func refresh() {
        let present = model.edgePresent
        let symbol: String
        let tip: String
        if !present {
            symbol = "rectangle.slash"
            tip = "Xeneon Edge disconnected"
        } else if model.hiddenToBadge {
            symbol = "rectangle.dashed"
            tip = "Xeneon Edge: desktop screen"
        } else {
            symbol = "menubar.rectangle"
            tip = "Xeneon Edge: Toolbox bar"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
            ?? NSImage(systemSymbolName: "rectangle", accessibilityDescription: tip)
        image?.isTemplate = true
        item.button?.image = image
        item.button?.toolTip = tip

        if lastEdgePresent != present {
            if present { clearDisconnectedNotification() } else { notifyDisconnected() }
            lastEdgePresent = present
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let present = model.edgePresent

        let status = NSMenuItem(title: present ? "Xeneon Edge connected" : "Xeneon Edge disconnected",
                                action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        if !present {
            let hint = NSMenuItem(title: "The Toolbox comes back when you plug it in", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }
        menu.addItem(.separator())

        let bar = NSMenuItem(title: "Toolbox Bar", action: present ? #selector(showBar) : nil, keyEquivalent: "")
        bar.target = self
        bar.state = present && !model.hiddenToBadge ? .on : .off
        menu.addItem(bar)

        let desktop = NSMenuItem(title: "Desktop Screen", action: present ? #selector(showDesktop) : nil, keyEquivalent: "")
        desktop.target = self
        desktop.state = present && model.hiddenToBadge ? .on : .off
        menu.addItem(desktop)

        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Xeneon Toolbox", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func showBar() { model.restoreFromBadge() }
    @objc private func showDesktop() { model.hideToBadge() }

    // MARK: Notification

    private func notifyDisconnected() {
        // UNUserNotificationCenter aborts the process outside a real app bundle.
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Xeneon Edge disconnected"
            content.body = "The Toolbox is waiting in the menu bar and comes back when you plug the panel in."
            // Same identifier: a new disconnect replaces the old notification.
            let req = UNNotificationRequest(identifier: "edge.disconnected", content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req)
        }
    }

    /// Remove the "disconnected" notification once the panel is back.
    private func clearDisconnectedNotification() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["edge.disconnected"])
    }
}
