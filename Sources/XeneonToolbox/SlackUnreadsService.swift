import AppKit
import Foundation
import ToolboxKit

/// Feeds the Slack tile from the state file the Slack desktop app writes.
/// No token: it reads the same unread counters Slack puts on its Dock badge.
/// Polls the file's modification date every few seconds (a 6 KB read only
/// when it changed), so it recovers on its own when Slack is installed,
/// signed in, or restarted.
@MainActor
final class SlackUnreadsService: ObservableObject {
    enum Status: Equatable {
        case loading
        case ready
        case notInstalled       // no state file anywhere
        case blocked            // macOS refused to let us read it
        case unreadable         // Slack changed its format
    }

    static let bundleID = "com.tinyspeck.slackmacgap"

    @Published private(set) var workspaces: [SlackWorkspaceUnreads] = []
    @Published private(set) var status: Status = .loading
    /// Counters only move while Slack runs; when it is closed they may be stale.
    @Published private(set) var slackRunning = false

    var totalMentions: Int { workspaces.reduce(0) { $0 + $1.mentions } }

    private var timer: Timer?
    private var lastRead: (url: URL, modified: Date)?
    private let files = SlackDesktopState.candidateFiles(home: FileManager.default.homeDirectoryForCurrentUser)

    /// Idempotent; the tile calls it when it appears.
    func start() {
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func open(_ workspace: SlackWorkspaceUnreads) {
        if let url = workspace.link, NSWorkspace.shared.open(url) { return }
        openSlack()
    }

    func openSlack() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) else { return }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Slack's data sits in its app container, which macOS guards. Full Disk
    /// Access lifts that guard; the poll picks the file up once it is on.
    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    private func refresh() {
        slackRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty
        let fm = FileManager.default
        let existing = files.filter { fm.fileExists(atPath: $0.path) }
        let modifiedDate = { (url: URL) in (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? nil }
        guard let url = SlackDesktopState.liveFile(among: existing, modified: modifiedDate) else {
            set(.notInstalled, [])
            return
        }
        let modified = modifiedDate(url)
        if let modified, let last = lastRead, last.url == url, last.modified == modified, status == .ready { return }
        do {
            let data = try Data(contentsOf: url)
            guard let list = SlackDesktopState.parse(data) else {
                set(.unreadable, [])
                return
            }
            if let modified { lastRead = (url, modified) }
            set(.ready, list)
        } catch {
            let code = (error as NSError).code
            let denied = code == NSFileReadNoPermissionError || (error as NSError).underlyingErrors.contains {
                ($0 as NSError).domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(($0 as NSError).code)
            }
            set(denied ? .blocked : .unreadable, [])
        }
    }

    private func set(_ status: Status, _ list: [SlackWorkspaceUnreads]) {
        if self.status != status { self.status = status }
        if workspaces != list { workspaces = list }
    }
}
