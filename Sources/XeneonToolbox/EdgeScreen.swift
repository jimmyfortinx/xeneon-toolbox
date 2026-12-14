import AppKit
import ToolboxKit
import XeneonTouchDriver

/// App-side view of the connected Edge: the driver's identity lookup plus the
/// display name AppKit knows (the driver module has no AppKit).
enum EdgeScreen {
    static func nameHint(_ id: CGDirectDisplayID) -> String? {
        screen(for: id)?.localizedName
    }

    static func current() -> EdgeDisplay? { EdgeDisplayLocator.current(nameHint: nameHint) }

    static func isEdge(_ id: CGDirectDisplayID) -> Bool { EdgeDisplayLocator.isEdge(id, nameHint: nameHint) }

    static func nsScreen() -> NSScreen? { current().flatMap { screen(for: $0.id) } }

    static var isPresent: Bool { current() != nil }

    static var origin: CGPoint { current()?.bounds.origin ?? .zero }

    static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { displayID(of: $0) == id }
    }

    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}

/// The screen the kiosk lives on: the Edge when it is connected, otherwise an
/// iPad used as a Sidecar display (unless the user turned that off). Touch
/// driving, the resolution advisor and the sharp-text mirror stay Edge-only;
/// on the iPad, macOS delivers input through Sidecar.
enum HostScreen {
    private static let useIPadKey = "ui.useIPadWithoutEdge"

    /// Use a Sidecar iPad when the Edge is not connected. On by default.
    static var useIPad: Bool {
        get { AppDefaults.shared.object(forKey: useIPadKey) as? Bool ?? true }
        set { AppDefaults.shared.set(newValue, forKey: useIPadKey) }
    }

    static func nsScreen() -> NSScreen? {
        EdgeScreen.nsScreen() ?? (useIPad ? ipadScreen() : nil)
    }

    /// True while the kiosk lives on the iPad (no Edge, iPad allowed and present).
    static var isOnIPad: Bool { EdgeScreen.nsScreen() == nil && useIPad && ipadScreen() != nil }

    /// Whether `id` is the iPad that currently hosts the kiosk.
    static func hostsKiosk(_ id: CGDirectDisplayID) -> Bool {
        guard isOnIPad, let s = ipadScreen() else { return false }
        return EdgeScreen.displayID(of: s) == id
    }

    static func ipadScreen() -> NSScreen? {
        NSScreen.screens.first { s in
            guard let id = EdgeScreen.displayID(of: s) else { return false }
            return SidecarDisplay.isIPad(vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id),
                                         name: s.localizedName)
        }
    }
}
