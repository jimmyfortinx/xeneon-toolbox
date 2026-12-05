import AppKit
import ToolboxKit

/// Feeds the Mail tile from Apple Mail, which holds the accounts (Gmail, work,
/// iCloud…) and keeps their sign-in fresh on its own. Reads the inbox once a
/// minute, and keeps Mail running in the background: it is launched hidden when
/// missing and relaunched a few seconds after it quits.
@MainActor
final class MailService: ObservableObject {
    enum Status: Equatable {
        case starting
        case ready
        case notAuthorized
        case noAccounts
        case failed(String)
    }

    @Published private(set) var status: Status = .starting
    @Published private(set) var rows: [MailRow] = []
    @Published private(set) var unreadTotal = 0
    @Published private(set) var accountCount = 0

    nonisolated static let bundleID = "com.apple.mail"
    private static let refreshInterval: TimeInterval = 60
    private static let relaunchDelay: TimeInterval = 5

    private var started = false
    private var refreshTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var readInFlight = false
    private var poweringOff = false

    /// Idempotent; the tile calls it when it appears.
    func start() {
        guard !started else { return }
        started = true
        let wnc = NSWorkspace.shared.notificationCenter
        observers.append(wnc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == Self.bundleID else { return }
            MainActor.assumeIsolated { self?.mailQuit() }
        })
        observers.append(wnc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == Self.bundleID else { return }
            // Give Mail a moment to load its accounts before the first read.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MainActor.assumeIsolated { self?.refresh() } }
        })
        // Logging out or shutting down quits Mail too: don't bring it back then.
        observers.append(wnc.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.poweringOff = true }
        })
        let t = Timer(timeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        t.tolerance = 10
        RunLoop.main.add(t, forMode: .common)
        refreshTimer = t
        if isMailRunning { refresh() } else { launchMail() }
    }

    func refresh() {
        guard started, isMailRunning, !readInFlight else { return }
        readInFlight = true
        Task.detached(priority: .utility) {
            let result = Self.read()
            await MainActor.run { self.apply(result) }
        }
    }

    private var isMailRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty
    }

    private func mailQuit() {
        guard started, !poweringOff else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.relaunchDelay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.poweringOff, !self.isMailRunning else { return }
                self.launchMail()
            }
        }
    }

    /// Opens Mail without a window or focus, so it never covers what you are doing.
    private func launchMail() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) else {
            status = .failed("Apple Mail is not installed")
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        config.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
    }

    private func apply(_ result: Result<MailSnapshot, MailFailure>) {
        readInFlight = false
        switch result {
        case .success(let snapshot):
            let newRows = MailInbox.rows(snapshot)
            if rows != newRows { rows = newRows }
            unreadTotal = snapshot.unreadTotal
            accountCount = snapshot.accounts.count
            status = snapshot.accounts.isEmpty ? .noAccounts : .ready
        case .failure(.notAuthorized):
            status = .notAuthorized
        case .failure(.other(let message)):
            // Keep the last good list on a passing hiccup.
            if rows.isEmpty { status = .failed(message) }
        }
    }

    nonisolated private static func read() -> Result<MailSnapshot, MailFailure> {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-l", "JavaScript", "-e", MailInbox.script]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { return .failure(.other("Could not run osascript")) }
        // Read before waiting: a full pipe would otherwise block osascript.
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            return .failure(MailInbox.failure(fromStderr: String(data: errData, encoding: .utf8) ?? ""))
        }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let snapshot = MailInbox.decode(text) else { return .failure(.other("Unexpected reply from Mail")) }
        return .success(snapshot)
    }
}
