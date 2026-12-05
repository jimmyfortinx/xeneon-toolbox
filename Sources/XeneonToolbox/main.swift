import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    // No Dock icon: the app lives on the Edge and in the menu bar.
    app.setActivationPolicy(.accessory)
    app.run()
}
