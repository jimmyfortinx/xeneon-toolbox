import AppKit
import Foundation
import Security
import SQLite3
import ToolboxKit

/// Feeds the Slack tile from the Slack desktop app, with no token to paste:
/// - the messages you missed come from each workspace's Activity feed, with
///   the app's own session (see `SlackActivityConnection`); reading its cookie
///   needs the "Slack Safe Storage" key, so macOS asks once for the keychain;
/// - the unread counters of Slack's state file stay as the fallback, and a
///   change to that file also reloads the Activity feeds.
/// Polls the state file's modification date every few seconds (a 6 KB read
/// only when it changed), so it recovers on its own when Slack is installed,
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

    /// Whether the tile can show the messages themselves.
    enum Previews: Equatable {
        case loading
        case ready
        case keychainDenied     // the keychain prompt was refused
        case unavailable        // no session in the app, or Slack refused it
    }

    static let bundleID = "com.tinyspeck.slackmacgap"

    @Published private(set) var workspaces: [SlackWorkspaceUnreads] = []
    @Published private(set) var status: Status = .loading
    /// Counters only move while Slack runs; when it is closed they may be stale.
    @Published private(set) var slackRunning = false

    /// The messages you missed, mentions of you or your groups first, then newest first.
    @Published private(set) var messages: [SlackMissedMessage] = []
    /// Unread Activity entries in all workspaces: the number on Slack's red badge.
    @Published private(set) var unreadTotal = 0
    @Published private(set) var previews: Previews = .loading
    /// More than one workspace delivers, so each message shows its workspace.
    @Published private(set) var multipleTeams = false
    /// Every workspace's WebSocket is connected, so changes show within seconds.
    @Published private(set) var live = false

    var totalMentions: Int { workspaces.reduce(0) { $0 + $1.mentions } }

    private var timer: Timer?
    private var lastRead: (url: URL, modified: Date)?
    private let files = SlackDesktopState.candidateFiles(home: FileManager.default.homeDirectoryForCurrentUser)

    private var connections: [String: SlackActivityConnection] = [:]
    private var appDirectory: URL?
    private var storageStamp: Date?
    private var keychainPassword: SafeStorageKey?
    private var keychainRefused = false
    private var loadingSession = false
    private var users = TileUsers()

    /// Each Slack tile calls it when it appears, and `stop()` when it goes
    /// away: the service runs while at least one tile shows it.
    func start() {
        guard users.add(), timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stop() {
        guard users.remove() else { return }
        AppLog.info("slack", "stopped: no Slack tile on screen")
        timer?.invalidate()
        timer = nil
        connections.values.forEach { $0.stop() }
        connections = [:]
        storageStamp = nil
    }

    func open(_ workspace: SlackWorkspaceUnreads) {
        if let url = workspace.link, NSWorkspace.shared.open(url) { return }
        openSlack()
    }

    func open(_ message: SlackMissedMessage) {
        if let url = message.link, NSWorkspace.shared.open(url) { return }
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

    /// Shows the keychain prompt again after it was refused.
    func allowKeychainAccess() {
        keychainRefused = false
        storageStamp = nil
        reloadSession()
    }

    // MARK: - State file (counters, fallback)

    private func refresh() {
        slackRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty
        let fm = FileManager.default
        let existing = files.filter { fm.fileExists(atPath: $0.path) }
        let modifiedDate = { (url: URL) in (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? nil }
        guard let url = SlackDesktopState.liveFile(among: existing, modified: modifiedDate) else {
            set(.notInstalled, [])
            return
        }
        // …/Slack/storage/root-state.json → …/Slack
        appDirectory = url.deletingLastPathComponent().deletingLastPathComponent()
        reloadSession()
        connections.values.forEach { $0.tick() }

        let modified = modifiedDate(url)
        if let modified, let last = lastRead, last.url == url, last.modified == modified, status == .ready { return }
        do {
            let data = try Data(contentsOf: url)
            guard let list = SlackDesktopState.parse(data) else {
                set(.unreadable, [])
                return
            }
            if let modified { lastRead = (url, modified) }
            let countersMoved = list.map(\.mentions) != workspaces.map(\.mentions)
            set(.ready, list)
            if countersMoved { connections.values.forEach { $0.signal() } }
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

    // MARK: - Session (Activity feeds)

    /// Reads the app's local storage again when any of its files changed.
    private func reloadSession() {
        guard let app = appDirectory, !loadingSession else { return }
        if keychainRefused { setPreviews(.keychainDenied); return }
        let storage = app.appendingPathComponent("Local Storage/leveldb")
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: storage, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let stamp = entries.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
        guard stamp == nil || stamp != storageStamp else { return }
        storageStamp = stamp

        loadingSession = true
        let cached = keychainPassword
        Task.detached(priority: .utility) {
            let values = ChromiumLocalStorage.read(directory: storage, origin: "https://app.slack.com")
            let teams = SlackTeamSession.Parse.teams(localConfig: values["localConfig_v2"] ?? "")
            let cookie = teams.isEmpty ? CookieRead.missing : Self.readCookie(app: app, password: cached)
            await MainActor.run { self.apply(teams: teams, cookie: cookie) }
        }
    }

    private func apply(teams: [SlackTeamSession], cookie: CookieRead) {
        loadingSession = false
        guard timer != nil else { return }   // stopped meanwhile
        AppLog.info("slack", "session: \(teams.count) workspace(s), cookie \(cookie.summary)")
        switch cookie {
        case .denied:
            keychainRefused = true
            replaceConnections(with: [], cookie: nil)
            setPreviews(.keychainDenied)
        case .missing:
            replaceConnections(with: [], cookie: nil)
            setPreviews(.unavailable)
        case .value(let value, let password):
            if let password { keychainPassword = password }
            replaceConnections(with: teams, cookie: value)
        }
    }

    private func replaceConnections(with teams: [SlackTeamSession], cookie: String?) {
        let wanted = Dictionary(uniqueKeysWithValues: teams.map { ($0.id, $0) })
        for (id, c) in connections where wanted[id] != c.session || c.cookie != cookie {
            c.stop()
            connections[id] = nil
        }
        guard let cookie else { publish(); return }
        for team in teams where connections[team.id] == nil {
            let c = SlackActivityConnection(session: team, cookie: cookie) { [weak self] in self?.publish() }
            connections[team.id] = c
            c.start()
        }
        publish()
    }

    private func publish() {
        let all = connections.values
        let ready = all.filter { $0.state == .ready }
        let list = ready.flatMap(\.messages).sorted {
            if $0.isPriority != $1.isPriority { return $0.isPriority }
            return $0.date > $1.date
        }
        if messages != list { messages = list }
        let total = ready.reduce(0) { $0 + $1.unreadTotal }
        if unreadTotal != total { unreadTotal = total }
        let many = ready.count > 1
        if multipleTeams != many { multipleTeams = many }
        let allLive = !ready.isEmpty && ready.allSatisfy(\.live)
        if live != allLive { live = allLive }

        if !ready.isEmpty { setPreviews(.ready) }
        else if keychainRefused { setPreviews(.keychainDenied) }
        else if !all.isEmpty, all.allSatisfy({ $0.state == .unauthorized || $0.state == .invalid }) { setPreviews(.unavailable) }
        else if all.isEmpty, previews == .ready { setPreviews(.unavailable) }
    }

    private func setPreviews(_ p: Previews) {
        if previews != p { previews = p }
    }

    // MARK: - The `d` cookie

    private enum CookieRead {
        case value(String, password: SafeStorageKey?)
        case denied
        case missing(String)

        static let missing = CookieRead.missing("no session")

        /// For the log: never the value.
        var summary: String {
            switch self {
            case .value(let v, _): return "read (\(v.count) chars)"
            case .denied: return "refused (keychain)"
            case .missing(let why): return "missing (\(why))"
            }
        }
    }

    /// The `d` cookie for slack.com. Slack encrypts it with its "Safe Storage"
    /// key; macOS asks once whether this app may read that key.
    private nonisolated static func readCookie(app: URL, password cached: SafeStorageKey?) -> CookieRead {
        var db: OpaquePointer?
        let uri = "file:\(app.appendingPathComponent("Cookies").path)?immutable=1"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return .missing("cookie database not readable")
        }
        defer { sqlite3_close(db) }
        let version = Int(scalar(db, "select value from meta where key = 'version'") ?? "") ?? 0
        var stmt: OpaquePointer?
        let sql = "select value, encrypted_value from cookies where name = 'd' and host_key = '.slack.com' order by last_access_utc desc limit 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return .missing("cookie query failed") }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return .missing("no d cookie") }
        if let plain = sqlite3_column_text(stmt, 0), !String(cString: plain).isEmpty {
            return .value(SlackCookieCrypto.headerValue(String(cString: plain)), password: nil)
        }
        let length = Int(sqlite3_column_bytes(stmt, 1))
        guard length > 0, let bytes = sqlite3_column_blob(stmt, 1) else { return .missing("empty d cookie") }
        let encrypted = Data(bytes: bytes, count: length)

        // The slack.com build and the App Store build each keep their own key.
        var failures: [String] = []
        for account in SlackCookieCrypto.keychainAccounts(appDirectory: app) {
            let key: SafeStorageKey
            if let cached, cached.account == account { key = cached } else {
                switch safeStoragePassword(account: account) {
                case .success(let data): key = SafeStorageKey(account: account, password: data)
                case .failure(let f) where f.denied: return .denied
                case .failure(let f): failures.append("\(account): keychain \(f.status)"); continue
                }
            }
            if let value = SlackCookieCrypto.decrypt(encrypted, password: key.password, databaseVersion: version) {
                return .value(SlackCookieCrypto.headerValue(value), password: key)
            }
            failures.append("\(account): decrypt failed")
        }
        return .missing("db v\(version), \(length) bytes; " + failures.joined(separator: ", "))
    }

    struct SafeStorageKey: Sendable {
        var account: String
        var password: Data
    }

    private struct KeychainFailure: Error { var denied: Bool; var status: OSStatus }

    private nonisolated static func safeStoragePassword(account: String) -> Result<Data, KeychainFailure> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Slack Safe Storage",
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, !data.isEmpty { return .success(data) }
        let refused: Set<OSStatus> = [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed]
        return .failure(KeychainFailure(denied: refused.contains(status), status: status))
    }

    private nonisolated static func scalar(_ db: OpaquePointer?, _ sql: String) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: text)
    }
}
