import Foundation
import ToolboxKit

/// One Slack workspace, signed in through the desktop app's session:
/// - the missed messages come from Slack's Activity feed (what Slack's red
///   badge counts), with the text of each message read once and kept;
/// - Slack's real-time WebSocket says when that list may have changed, and
///   the feed loads again a moment later;
/// - without the WebSocket, the feed still loads every 5 minutes.
@MainActor
final class SlackActivityConnection {
    enum State: Equatable { case loading, ready, unauthorized, invalid, offline }

    let session: SlackTeamSession
    let cookie: String
    private(set) var state: State = .loading
    private(set) var messages: [SlackMissedMessage] = []
    /// Every unread Activity entry, including those not read in full.
    private(set) var unreadTotal = 0
    private(set) var live = false

    /// The text of at most this many entries is read; the rest only counts.
    private static let detailLimit = 12
    private static let fallbackInterval: TimeInterval = 300
    private static let minFetchSpacing: TimeInterval = 4
    private static let signalDelay: TimeInterval = 1.5
    private static let pingInterval: TimeInterval = 30

    private let onChange: () -> Void
    private let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    private var people: [String: SlackPerson] = [:]
    private var conversations: [String: SlackConversation] = [:]
    private var texts: [String: SlackMessage] = [:]
    private var missing: Set<String> = []
    private var watched: Set<String> = []

    private var started = false
    private var fetching = false
    private var fetchAgain = false
    private var lastFetch: Date?
    private var pendingSignal: DispatchWorkItem?

    private var socket: URLSessionWebSocketTask?
    private var socketGeneration = 0
    private var reconnectDelay: TimeInterval = 5
    private var reconnect: DispatchWorkItem?
    private var pingTimer: Timer?
    private var pingId = 0

    init(session: SlackTeamSession, cookie: String, onChange: @escaping () -> Void) {
        self.session = session
        self.cookie = cookie
        self.onChange = onChange
    }

    func start() {
        guard !started else { return }
        started = true
        fetch()
        connect()
    }

    func stop() {
        started = false
        pendingSignal?.cancel(); pendingSignal = nil
        reconnect?.cancel(); reconnect = nil
        disconnect()
    }

    /// Called every few seconds by the service: the 5-minute fallback.
    func tick() {
        let interval = state == .ready ? Self.fallbackInterval : 30
        if Date().timeIntervalSince(lastFetch ?? .distantPast) >= interval { fetch() }
    }

    /// Something outside the WebSocket says the counts moved (Slack's state file).
    func signal() { scheduleSignalFetch() }

    // MARK: - The list

    private func fetch() {
        guard started else { return }
        if fetching { fetchAgain = true; return }
        fetching = true
        lastFetch = Date()
        Task { await load() }
    }

    private func load() async {
        let params = ["types": SlackActivityFeed.types, "mode": "chrono_reads_and_unreads",
                      "limit": "40", "unread_only": "true", "archive_only": "false", "snooze_only": "false"]
        if let data = await post("activity.feed", params) {
            let parsed = SlackActivityFeed.parse(data)
            if case .items(let refs) = parsed {
                if state != .ready { AppLog.info("slack", "\(session.name): \(refs.count) unread Activity entries") }
            } else {
                let error = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                AppLog.error("slack", "\(session.name): activity.feed \(parsed == .unauthorized ? "refused" : "unreadable") (\(error ?? "\(data.count) bytes"))")
            }
            switch parsed {
            case .unauthorized:
                state = .unauthorized
                messages = []; unreadTotal = 0
                disconnect()
            case .invalid:
                state = .invalid
            case .items(let refs):
                var built: [SlackMissedMessage] = []
                for ref in refs.prefix(Self.detailLimit) { built.append(await message(for: ref)) }
                guard started else { fetching = false; return }
                messages = built
                unreadTotal = refs.count
                watched = Set(refs.map(\.channelId))
                state = .ready
            }
        } else if state != .ready {
            AppLog.error("slack", "\(session.name): activity.feed unreachable")
            state = .offline
        }
        fetching = false
        onChange()
        if fetchAgain {
            fetchAgain = false
            fetch()
        }
    }

    private func message(for ref: SlackActivityRef) async -> SlackMissedMessage {
        let conversation = await conversation(ref.channelId)
        let message = await text(of: ref)
        var author = "Slack", avatar: URL?
        if ref.kind == .reaction, let user = ref.reactionUserId, let p = await person(user) {
            author = p.name; avatar = p.avatarURL
        } else if let user = message?.userId, let p = await person(user) {
            author = p.name; avatar = p.avatarURL
        } else if let bot = message?.botName {
            author = bot; avatar = message?.botIconURL
        } else if let im = conversation?.imUserId, let p = await person(im) {
            author = p.name; avatar = p.avatarURL
        }
        var body = "Message not available"
        if let raw = message?.text {
            for id in Self.mentionedUsers(raw).prefix(5) { _ = await person(id) }
            body = SlackText.plain(raw) { [people, conversations] reference in
                switch reference {
                case .user(let id): return people[id]?.name
                case .channel(let id): return conversations[id]?.name
                case .group: return nil
                }
            }
        }
        if ref.kind == .reaction {
            let emoji = ref.reactionName.map { SlackText.plain(":\($0):") { _ in nil } } ?? "a reaction"
            body = "\(emoji) on: \(body)"
        }
        return SlackMissedMessage(
            id: "\(session.id):\(ref.key)", teamId: session.id, teamName: session.name, teamIconURL: session.iconURL,
            kind: ref.kind, author: author, avatarURL: avatar,
            place: SlackMissedMessage.place(kind: ref.kind, conversation: conversation, isThread: ref.threadTs != nil),
            text: body, date: ref.date, unreadCount: ref.unreadCount,
            link: SlackMissedMessage.link(team: session.id, channel: ref.channelId, ts: ref.ts, threadTs: ref.threadTs))
    }

    static func mentionedUsers(_ text: String) -> [String] {
        text.components(separatedBy: "<@").dropFirst().compactMap { part in
            let id = part.prefix { $0 != ">" && $0 != "|" }
            return id.isEmpty ? nil : String(id)
        }
    }

    private func text(of ref: SlackActivityRef) async -> SlackMessage? {
        let key = "\(ref.channelId):\(ref.ts)"
        if let cached = texts[key] { return cached }
        if missing.contains(key) { return nil }
        let data: Data?
        if let thread = ref.threadTs {
            data = await post("conversations.replies", ["channel": ref.channelId, "ts": thread, "oldest": ref.ts,
                                                        "latest": ref.ts, "inclusive": "true", "limit": "1"])
        } else {
            data = await post("conversations.history", ["channel": ref.channelId, "latest": ref.ts,
                                                        "inclusive": "true", "limit": "1"])
        }
        guard let data else { return nil }   // offline: try again next time
        switch SlackAPI.message(data, ts: ref.ts) {
        case .success(let m?): texts[key] = m; return m
        case .success(nil), .failure: missing.insert(key); return nil
        }
    }

    private func person(_ id: String) async -> SlackPerson? {
        if let p = people[id] { return p }
        guard let data = await post("users.info", ["user": id]), case .success(let p) = SlackAPI.person(data) else { return nil }
        people[id] = p
        return p
    }

    private func conversation(_ id: String) async -> SlackConversation? {
        if let c = conversations[id] { return c }
        guard let data = await post("conversations.info", ["channel": id]),
              case .success(let c) = SlackAPI.conversation(data) else { return nil }
        conversations[id] = c
        return c
    }

    private func post(_ method: String, _ params: [String: String]) async -> Data? {
        var request = URLRequest(url: session.apiBase.appendingPathComponent(method))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("d=\(cookie)", forHTTPHeaderField: "Cookie")
        var form = URLComponents()
        form.queryItems = (params.merging(["token": session.token]) { a, _ in a })
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        guard let (data, response) = try? await http.data(for: request),
              (response as? HTTPURLResponse)?.statusCode ?? 0 < 500 else { return nil }
        return data
    }

    // MARK: - Change signal (real-time WebSocket)

    private func connect() {
        guard started, socket == nil, state != .unauthorized else { return }
        socketGeneration += 1
        let generation = socketGeneration
        Task {
            guard let data = await post("rtm.connect", ["batch_presence_aware": "1", "presence_sub": "false"]),
                  case .success(let url) = SlackAPI.socketURL(data) else {
                AppLog.error("slack", "\(session.name): rtm.connect failed")
                if generation == socketGeneration { socketClosed() }
                return
            }
            guard started, generation == socketGeneration, socket == nil else { return }
            var request = URLRequest(url: url)
            request.setValue("d=\(cookie)", forHTTPHeaderField: "Cookie")
            let task = http.webSocketTask(with: request)
            task.maximumMessageSize = 4 << 20
            socket = task
            task.resume()
            receive(task, generation: generation)
            pingTimer?.invalidate()
            pingTimer = Timer.scheduledTimer(withTimeInterval: Self.pingInterval, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.ping(generation: generation) }
            }
        }
    }

    private func ping(generation: Int) {
        guard generation == socketGeneration, let socket else { return }
        pingId += 1
        socket.send(.string(SlackRealtime.ping(id: pingId))) { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in if generation == self?.socketGeneration { self?.socketClosed() } }
        }
    }

    private func receive(_ task: URLSessionWebSocketTask, generation: Int) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, generation == self.socketGeneration else { return }
                switch result {
                case .failure:
                    self.socketClosed()
                case .success(let message):
                    var text: String?
                    switch message {
                    case .string(let s): text = s
                    case .data(let d): text = String(data: d, encoding: .utf8)
                    @unknown default: text = nil
                    }
                    if let text { self.handle(text) }
                    if generation == self.socketGeneration { self.receive(task, generation: generation) }
                }
            }
        }
    }

    private func handle(_ text: String) {
        switch SlackRealtime.classify(text, userId: session.userId, watched: watched) {
        case .hello:
            if !live { AppLog.info("slack", "\(session.name): real-time connected") }
            setLive(true)
            reconnectDelay = 5
            // Anything missed while the socket was down.
            if let last = lastFetch, Date().timeIntervalSince(last) > 10 { scheduleSignalFetch() }
        case .goodbye:
            socketClosed()
        case .activityMayHaveChanged:
            scheduleSignalFetch()
        case .other:
            break
        }
    }

    /// Changes come in bursts: wait a moment, and keep requests a few seconds apart.
    private func scheduleSignalFetch() {
        guard started, pendingSignal == nil else { return }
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
        guard started, reconnect == nil, state != .unauthorized else { return }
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
        pingTimer?.invalidate(); pingTimer = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        setLive(false)
    }

    private func setLive(_ value: Bool) {
        guard live != value else { return }
        live = value
        onChange()
    }
}
