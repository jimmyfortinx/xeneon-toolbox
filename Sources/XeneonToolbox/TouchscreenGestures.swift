import AppKit

/// Touchscreen Gestures is a third-party macOS driver that can run the Edge's
/// touch panel on its own. Two drivers on one digitizer fight over the exclusive
/// seize, so while its driver runs the toolbox steps aside: it never opens the
/// digitizer (so macOS never asks for Input Monitoring) and hides its own touch
/// settings. When the driver goes away for good, the toolbox takes touch back.
@MainActor
final class TouchscreenGestures {
    nonisolated static let driverBundleID = "com.touchscreen.gestures.driver"

    /// Its login item. While it exists, a driver that isn't running yet is most
    /// likely still starting (app launched at login) or being restarted by launchd.
    private static var launchAgentPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.touchscreen.gestures.plist").path
    }

    /// How long to wait at launch for a driver whose login item is installed.
    private static let launchGrace: TimeInterval = 10
    /// How long a stopped driver must stay gone before touch is taken back.
    /// launchd restarts a crashed driver after 10 s (its ThrottleInterval).
    private static let restartGrace: TimeInterval = 15

    /// nil until the first decision is made.
    private(set) var isActive: Bool?
    /// Called on the main actor each time the answer changes (and once at start).
    var onChange: ((Bool) -> Void)?

    private var observers: [NSObjectProtocol] = []
    private var pending: DispatchWorkItem?

    static func driverRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: driverBundleID).isEmpty
    }

    func start() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                            object: nil, queue: .main) { [weak self] note in
            guard Self.isDriver(note) else { return }
            Task { @MainActor in
                AppLog.info("touch", "Touchscreen Gestures driver started")
                self?.pending?.cancel()
                self?.set(true)
            }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                            object: nil, queue: .main) { [weak self] note in
            guard Self.isDriver(note) else { return }
            Task { @MainActor in
                AppLog.info("touch", "Touchscreen Gestures driver stopped — taking touch back if it stays off")
                self?.recheck(after: Self.restartGrace)
            }
        })

        if Self.driverRunning() {
            set(true)
        } else if FileManager.default.fileExists(atPath: Self.launchAgentPath) {
            AppLog.info("touch", "Touchscreen Gestures is installed but not running yet — waiting before starting touch")
            recheck(after: Self.launchGrace)
        } else {
            set(false)
        }
    }

    private func recheck(after delay: TimeInterval) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.pending = nil
                self?.set(Self.driverRunning())
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func set(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        onChange?(active)
    }

    private nonisolated static func isDriver(_ note: Notification) -> Bool {
        (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == driverBundleID
    }
}
