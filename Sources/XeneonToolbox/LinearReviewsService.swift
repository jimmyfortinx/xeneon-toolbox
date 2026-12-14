import AppKit
import Foundation
import SQLite3
import ToolboxKit

/// Feeds the Linear tile with Linear › Reviews › Needs your review, using the
/// session of the Linear desktop app (no token, no sign-in here):
/// - the list comes from Linear's GraphQL API (one request, about 12 KB);
/// - Linear's sync WebSocket says when a pull request that names you changed,
///   and the list loads again a moment later;
/// - without the WebSocket, the list still loads every 5 minutes;
/// - the filter saved in the Reviews view is read from the app's local
///   storage, and a change to it shows within a few seconds.
@MainActor
final class LinearReviewsService: ObservableObject {
    enum Status: Equatable {
        case loading
        case ready
        case notInstalled      // no Linear desktop app data
        case signedOut         // the app has no session, or Linear refused it
        case unreadable        // Linear changed its data or its API
        case offline           // Linear could not be reached and no list is known
    }

    static let bundleID = "com.linear"

    @Published private(set) var reviews: [LinearReview] = []
    @Published private(set) var status: Status = .loading
    /// Filter fields the tile cannot apply (the list may be longer than Linear's).
    @Published private(set) var unsupportedFilter: [String] = []
    /// The WebSocket is connected, so changes show within seconds.
    @Published private(set) var live = false

    private static let appSupport = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Linear")
    private static let storageDir = appSupport.appendingPathComponent("Local Storage/leveldb")
    private static let cookiesFile = appSupport.appendingPathComponent("Cookies")
    private static let fallbackInterval: TimeInterval = 300
    private static let minFetchSpacing: TimeInterval = 5
    private static let signalDelay: TimeInterval = 2

    private var session: LinearSession?
    private var cookieHeader: String?
    private var filter: LinearReviewFilter?
    private var unfiltered: [LinearReview] = []
    private var storageStamp: Date?
    private var timer: Timer?
    private var lastFetch: Date?
    private var fetching = false
    private var fetchAgain = false
    private var pendingSignal: DispatchWorkItem?
    private var started = false
    private var users = TileUsers()

    private let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()
    private var socket: URLSessionWebSocketTask?
    private var socketGeneration = 0
    private var reconnectDelay: TimeInterval = 5
    private var reconnect: DispatchWorkItem?

    /// Each Linear reviews tile calls it when it appears, and `stop()` when it
    /// goes away: the service runs while at least one tile shows it.
    func start() {
        guard users.add(), !started else { return }
        started = true
        reloadLocalState(force: true)
        fetch()
        connect()
        // A cheap check every 4 s: the storage folder's dates (filter or
        // account changes) and the 5-minute fallback.
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func stop() {
        guard users.remove() else { return }
        started = false
        timer?.invalidate(); timer = nil
        pendingSignal?.cancel(); pendingSignal = nil
        reconnect?.cancel(); reconnect = nil
        disconnect()
    }

    /// Opens the review in the Linear app (it registers `linear://` and routes
    /// the path like a linear.app link), else on the web.
    func open(_ review: LinearReview) {
        guard let web = review.appURL ?? review.githubURL else { return }
        if web.host == "linear.app",
           let deep = URL(string: web.absoluteString.replacingOccurrences(of: "https://linear.app/", with: "linear://")),
           NSWorkspace.shared.urlForApplication(toOpen: deep) != nil {
            NSWorkspace.shared.open(deep)
        } else {
            NSWorkspace.shared.open(web)
        }
    }

    func openLinear() {
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        } else if let url = URL(string: "https://linear.app/download") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Local state (session, cookies, saved filter)

    private func tick() {
        reloadLocalState(force: false)
        // Every 5 minutes as a fallback; every 30 s while no list could be loaded yet.
        let interval = status == .ready ? Self.fallbackInterval : 30
        if Date().timeIntervalSince(lastFetch ?? .distantPast) >= interval { fetch() }
    }

    /// Reads the app's local storage again when any of its files changed.
    private func reloadLocalState(force: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: Self.storageDir.path) else {
            session = nil
            set(.notInstalled)
            return
        }
        let files = (try? fm.contentsOfDirectory(at: Self.storageDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let stamp = files.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
        if !force, stamp == storageStamp { return }
        storageStamp = stamp

        let values = ChromiumLocalStorage.read(directory: Self.storageDir, origin: "https://linear.app")
        guard let storeJSON = values["ApplicationStore"], let newSession = LinearSession.parse(applicationStore: storeJSON) else {
            session = nil
            set(values.isEmpty ? .unreadable : .signedOut)
            return
        }
        let accountChanged = newSession != session
        session = newSession
        let key = newSession.reviewsFilterKey(among: values.keys)
        let newFilter = key.flatMap { values[$0] }.flatMap(LinearReviewFilter.parse)
        if newFilter != filter || force {
            filter = newFilter
            if unsupportedFilter != (newFilter?.unsupportedFields ?? []) { unsupportedFilter = newFilter?.unsupportedFields ?? [] }
            publish()
        }
        if accountChanged, !force {
            cookieHeader = nil
            fetch()
            disconnect()
            connect()
        }
    }

    /// The linear.app cookies of the desktop app, read straight from its
    /// cookie database (Linear stores them unencrypted).
    private static func readCookies() -> String? {
        var db: OpaquePointer?
        let uri = "file:\(cookiesFile.path)?immutable=1"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "select name, value from cookies where host_key = '.linear.app' or host_key = 'linear.app'"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        var parts: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let name = sqlite3_column_text(stmt, 0), let value = sqlite3_column_text(stmt, 1) else { continue }
            let v = String(cString: value)
            if !v.isEmpty { parts.append("\(String(cString: name))=\(v)") }
        }
        return parts.contains(where: { $0.hasPrefix("session:") }) ? parts.joined(separator: "; ") : nil
    }

    private func cookies(refresh: Bool = false) -> String? {
        if refresh || cookieHeader == nil { cookieHeader = Self.readCookies() }
        return cookieHeader
    }

    private func headers(for session: LinearSession, cookies: String) -> [String: String] {
        [
            "Cookie": cookies,
            "Origin": "https://linear.app",
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            "useraccount": session.userAccountId,
            "user": session.userId,
        ]
    }

    // MARK: - The list (GraphQL)

    private func fetch() {
        guard started else { return }
        if fetching { fetchAgain = true; return }
        guard let session else { return }
        guard let cookies = cookies() else { set(.signedOut); return }
        fetching = true
        lastFetch = Date()
        let headers = headers(for: session, cookies: cookies)
        Task {
            let result = await Self.load(http: http, userId: session.userId, headers: headers)
            await MainActor.run { self.finish(result, session: session) }
        }
    }

    private enum LoadResult { case list([LinearReview]), unauthorized, invalid, offline }

    private nonisolated static func load(http: URLSession, userId: String, headers: [String: String]) async -> LoadResult {
        var all: [LinearReview] = []
        var cursor: String?
        for _ in 0..<5 {
            var request = URLRequest(url: LinearReviewsAPI.endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
            request.httpBody = LinearReviewsAPI.body(userId: userId, after: cursor)
            guard let (data, _) = try? await http.data(for: request) else { return .offline }
            switch LinearReviewsAPI.parse(data, viewerId: userId) {
            case .unauthorized: return .unauthorized
            case .invalid: return .invalid
            case .page(let reviews, let next):
                all += reviews
                guard let next else { return .list(LinearReviewsAPI.sorted(all)) }
                cursor = next
            }
        }
        return .list(LinearReviewsAPI.sorted(all))
    }

    private var retriedAuth = false

    private func finish(_ result: LoadResult, session: LinearSession) {
        fetching = false
        switch result {
        case .list(let list):
            retriedAuth = false
            unfiltered = list
            set(.ready)
            publish()
        case .unauthorized:
            // The app may have signed in again since the cookies were read.
            if !retriedAuth, cookies(refresh: true) != nil {
                retriedAuth = true
                fetchAgain = true
            } else {
                unfiltered = []
                set(.signedOut)
                publish()
            }
        case .invalid:
            set(.unreadable)
        case .offline:
            if status != .ready { set(.offline) }
        }
        if fetchAgain {
            fetchAgain = false
            fetch()
        }
    }

    private func publish() {
        let list = filter.map { f in unfiltered.filter(f.matches) } ?? unfiltered
        if reviews != list { reviews = list }
    }

    private func set(_ s: Status) {
        if status != s { status = s }
    }

    // MARK: - Change signal (sync WebSocket)

    private func connect() {
        guard started, socket == nil, let session, let url = LinearSync.url(for: session), let cookies = cookies() else { return }
        var request = URLRequest(url: url)
        headers(for: session, cookies: cookies).forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let task = http.webSocketTask(with: request)
        task.maximumMessageSize = 16 << 20
        socketGeneration += 1
        let generation = socketGeneration
        socket = task
        task.resume()
        task.send(.string(LinearSync.handshake(for: session))) { _ in }
        receive(task, generation: generation, userId: session.userId)
    }

    private func receive(_ task: URLSessionWebSocketTask, generation: Int, userId: String) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, generation == self.socketGeneration else { return }
                switch result {
                case .failure:
                    self.socketClosed()
                case .success(let message):
                    let text: String?
                    switch message {
                    case .string(let s): text = s
                    case .data(let d): text = LinearSync.text(fromBinary: d)
                    @unknown default: text = nil
                    }
                    if let text { self.handle(text, userId: userId) }
                    self.receive(task, generation: generation, userId: userId)
                }
            }
        }
    }

    private func handle(_ text: String, userId: String) {
        switch LinearSync.classify(text, userId: userId) {
        case .notSignedIn:
            cookieHeader = nil
            socketClosed()
        case .reviewsMayHaveChanged:
            markLive()
            scheduleSignalFetch()
        case .other:
            markLive()
        }
    }

    private func markLive() {
        if !live { live = true }
        reconnectDelay = 5
    }

    /// Changes come in bursts: wait a moment, and keep requests a few seconds apart.
    private func scheduleSignalFetch() {
        guard pendingSignal == nil else { return }
        let sinceLast = lastFetch.map { Date().timeIntervalSince($0) } ?? .infinity
        let delay = max(Self.signalDelay, Self.minFetchSpacing - sinceLast)
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.pendingSignal = nil
                self?.fetch()
            }
        }
        pendingSignal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func socketClosed() {
        disconnect()
        guard started, reconnect == nil else { return }
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, Self.fallbackInterval)
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.reconnect = nil
                self?.connect()
            }
        }
        reconnect = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func disconnect() {
        socketGeneration += 1
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        if live { live = false }
    }
}
