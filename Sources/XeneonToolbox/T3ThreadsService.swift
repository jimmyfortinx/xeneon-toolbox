import Foundation
import ToolboxKit

/// Feeds the T3 Code tile: one live `/ws` subscription per T3 Code environment
/// (the local server, plus any remote server added in Settings), merged into
/// one list of threads that want the user's attention.
@MainActor
final class T3ThreadsService: ObservableObject {
    struct RemoteEnvironment: Codable, Equatable, Identifiable {
        var id = UUID()
        var origin: String          // e.g. https://t3.my-programs.com
        /// A DPoP-bound access token from a pairing code (renewed by the app),
        /// or a bearer token from `t3 auth session issue` when `dpopKey` is nil.
        var token: String
        var dpopKey: String?
        var expiresAt: Date?
    }

    @Published private(set) var rows: [T3ThreadRow] = []
    /// One short line per environment that is not delivering (closed, token refused…).
    @Published private(set) var problems: [String] = []
    @Published private(set) var remotes: [RemoteEnvironment] = []
    /// False until at least one environment delivered a snapshot.
    @Published private(set) var loaded = false

    private var connections: [String: T3Connection] = [:]
    private var started = false
    private var refreshTimer: Timer?

    init() { remotes = RemoteStore.load() }

    /// Idempotent; the tile calls it when it appears.
    func start() {
        guard !started else { return }
        started = true
        rebuildConnections()
        // Snoozes expire and ages move on without any server event.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.publish() }
        }
    }

    /// Adds a server from a pairing code or link (T3 › Authorized clients ›
    /// Create link), or from a token made with `t3 auth session issue`.
    /// Returns a short error to show, or nil when the server was added.
    func addRemote(origin: String, credential: String) async -> String? {
        var o = Self.normalizedOrigin(origin)
        let text = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        if T3Auth.looksLikeSessionToken(text) {
            guard URL(string: o)?.host != nil else { return "Enter the server address" }
            save(RemoteEnvironment(origin: o, token: text))
            return nil
        }
        guard let pairing = T3Auth.pairingCode(from: text) else { return "Paste a pairing code or link" }
        if o.isEmpty, let linked = pairing.origin { o = linked }
        guard let host = URL(string: o)?.host else { return "Enter the server address" }
        let key = T3DPoPKey()
        switch await T3Auth.exchange(origin: o, code: pairing.code, key: key) {
        case .success(let access):
            save(RemoteEnvironment(origin: o, token: access.token, dpopKey: key.rawValue, expiresAt: access.expiresAt))
            return nil
        case .failure(.refused):
            return "Code refused. A code works once, for a few minutes: create a new link and paste it right away."
        case .failure(.unavailable):
            return "\(host) does not answer"
        }
    }

    private func save(_ remote: RemoteEnvironment) {
        remotes.removeAll { $0.origin == remote.origin }
        remotes.append(remote)
        RemoteStore.save(remotes)
        if started { rebuildConnections() }
    }

    private static func normalizedOrigin(_ text: String) -> String {
        var o = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while o.hasSuffix("/") { o.removeLast() }
        if !o.isEmpty, !o.contains("://") { o = "https://" + o }
        return o
    }

    fileprivate func remote(_ id: UUID) -> RemoteEnvironment? { remotes.first { $0.id == id } }

    /// Keeps a renewed token without restarting the connection that renewed it.
    fileprivate func storeRenewed(_ remote: RemoteEnvironment) {
        guard let i = remotes.firstIndex(where: { $0.id == remote.id }) else { return }
        remotes[i] = remote
        RemoteStore.save(remotes)
    }

    func removeRemote(_ id: UUID) {
        remotes.removeAll { $0.id == id }
        RemoteStore.save(remotes)
        if started { rebuildConnections() }
    }

    private func rebuildConnections() {
        var wanted: [String: T3Connection.Source] = ["local": .local]
        for r in remotes { wanted[r.origin] = .remote(id: r.id, origin: r.origin) }
        for (key, c) in connections where wanted[key] == nil || wanted[key] != c.source {
            c.stop(); connections[key] = nil
        }
        for (key, source) in wanted where connections[key] == nil {
            let c = T3Connection(source: source, service: self) { [weak self] in self?.publish() }
            connections[key] = c
            c.start()
        }
        publish()
    }

    private func publish() {
        let now = Date()
        var all: [T3ThreadRow] = []
        var issues: [String] = []
        for key in connections.keys.sorted() {
            guard let c = connections[key] else { continue }
            all += c.rows(now: now)
            if let p = c.problem { issues.append(p) }
        }
        let sorted = T3ThreadFeed.sorted(all)
        if sorted != rows { rows = sorted }
        if issues != problems { problems = issues }
        let anyLoaded = connections.values.contains { $0.isLoaded }
        if anyLoaded != loaded { loaded = anyLoaded }
    }

    /// Remote servers and their tokens, in a private file (0600) next to the
    /// app's other data. Tokens are read-only (`orchestration:read`).
    private enum RemoteStore {
        static var url: URL? {
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("XeneonToolbox/t3-remotes.json")
        }
        static func load() -> [RemoteEnvironment] {
            guard let url, let data = try? Data(contentsOf: url) else { return [] }
            return (try? JSONDecoder().decode([RemoteEnvironment].self, from: data)) ?? []
        }
        static func save(_ remotes: [RemoteEnvironment]) {
            guard let url, let data = try? JSONEncoder().encode(remotes) else { return }
            T3PrivateFile.write(data, to: url)
        }
    }
}

enum T3PrivateFile {
    static func write(_ data: Data, to url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// MARK: - One environment

@MainActor
private final class T3Connection {
    enum Source: Equatable {
        case local
        case remote(id: UUID, origin: String)
    }

    let source: Source
    private weak var service: T3ThreadsService?
    private(set) var problem: String?
    private var state = T3ShellState()
    private var environmentId = ""
    private var environmentLabel = ""
    private var loop: Task<Void, Never>?
    private let onChange: () -> Void

    var isLoaded: Bool { state.loaded }

    init(source: Source, service: T3ThreadsService, onChange: @escaping () -> Void) {
        self.source = source
        self.service = service
        self.onChange = onChange
    }

    func rows(now: Date) -> [T3ThreadRow] {
        guard state.loaded, !environmentId.isEmpty else { return [] }
        return T3ThreadFeed.rows(state, environmentId: environmentId, environmentLabel: environmentLabel, now: now)
    }

    func start() {
        loop = Task { [weak self] in
            var delay: UInt64 = 2
            while !Task.isCancelled {
                guard let self else { return }
                let outcome = await self.runOnce()
                if Task.isCancelled { return }
                switch outcome {
                case .retrySoon: delay = 2
                case .backOff: delay = min(delay * 2, 60)
                case .waitLong: delay = 600
                }
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            }
        }
    }

    func stop() { loop?.cancel(); loop = nil }

    private enum Outcome: Error { case retrySoon, backOff, waitLong }

    private func setProblem(_ p: String?) {
        guard p != problem else { return }
        problem = p
        onChange()
    }

    private func runOnce() async -> Outcome {
        // 1. Where is the server, and does it speak our protocol?
        guard let origin = resolveOrigin() else {
            reset(); setProblem(nil)            // T3 Code is not running: nothing to show, no alarm
            return .backOff
        }
        guard let descriptor = await T3API.descriptor(origin: origin) else {
            reset(); setProblem(isLocal ? nil : "\(host(origin)) does not answer")
            return .backOff
        }
        let version = descriptor.orchestrationProtocolVersion ?? t3OrchestrationProtocol
        if version != t3OrchestrationProtocol {
            reset()
            setProblem("\(descriptor.label ?? host(origin)) uses T3 protocol \(version); update Xeneon Toolbox")
            return .waitLong
        }
        environmentId = descriptor.environmentId ?? ""
        environmentLabel = descriptor.label ?? host(origin)

        // 2. Credentials.
        let auth: T3Socket.Auth
        var keeper: Task<Void, Never>?
        defer { keeper?.cancel() }
        switch source {
        case .local:
            guard let t = await T3LocalSession.token() else {
                setProblem("Could not get a T3 Code access token")
                return .backOff
            }
            auth = .bearer(t)
        case .remote(let id, _):
            guard let remote = service?.remote(id) else { return .waitLong }
            guard let raw = remote.dpopKey else { auth = .bearer(remote.token); break }
            guard let key = T3DPoPKey(rawValue: raw) else {
                setProblem("\(environmentLabel): pair again in Settings")
                return .waitLong
            }
            switch await ticket(id: id, origin: origin, key: key) {
            case .success(let t): auth = .ticket(t, key)
            case .failure(let outcome): return outcome
            }
            keeper = Task { [weak self] in await self?.keepFresh(id: id, origin: origin, key: key) }
        }

        // 3. Subscribe and stay connected until something breaks.
        let result = await T3Socket.run(origin: origin, auth: auth) { [weak self] item in
            guard let self else { return .unchanged }
            let outcome = self.state.apply(item)
            if outcome == .changed, self.state.loaded { self.setProblem(nil); self.onChange() }
            return outcome
        }
        switch result {
        case .closed:
            return .retrySoon
        case .unauthorized:
            reset()
            if isLocal {
                T3LocalSession.discard()       // issue a fresh one on the next try
                return .retrySoon
            }
            setProblem("\(environmentLabel): token refused, add a new one in Settings")
            return .waitLong
        case .incompatible:
            reset()
            setProblem("\(environmentLabel) changed its T3 protocol; update Xeneon Toolbox")
            return .waitLong
        case .failed:
            if !isLocal { setProblem("\(environmentLabel) is unreachable") }
            return .backOff
        }
    }

    private var isLocal: Bool { source == .local }

    /// A WebSocket ticket for a paired server, renewing the access token first
    /// when it is about to expire.
    private func ticket(id: UUID, origin: String, key: T3DPoPKey) async -> Result<String, Outcome> {
        var renewed = false
        attempt: for _ in 0..<2 {
            guard var remote = service?.remote(id) else { return .failure(.waitLong) }
            if (remote.expiresAt ?? .distantPast).timeIntervalSinceNow < 300 {
                switch await T3Auth.renew(origin: origin, token: remote.token, key: key) {
                case .success(let access):
                    remote.token = access.token
                    remote.expiresAt = access.expiresAt
                    service?.storeRenewed(remote)
                    renewed = true
                case .failure(.refused):
                    reset(); setProblem("\(environmentLabel): pairing ended, pair again in Settings")
                    return .failure(.waitLong)
                case .failure(.unavailable):
                    setProblem("\(environmentLabel) is unreachable")
                    return .failure(.backOff)
                }
            }
            switch await T3Auth.webSocketTicket(origin: origin, token: remote.token, key: key) {
            case .success(let ticket):
                return .success(ticket)
            case .failure(.unavailable):
                setProblem("\(environmentLabel) is unreachable")
                return .failure(.backOff)
            case .failure(.refused):
                if renewed { break attempt }
                remote.expiresAt = nil              // renew, then try once more
                service?.storeRenewed(remote)
            }
        }
        reset(); setProblem("\(environmentLabel): access refused, pair again in Settings")
        return .failure(.waitLong)
    }

    /// Renews a paired server's token while the socket stays open, so the
    /// server keeps the session alive (it ends after 30 days without renewal).
    private func keepFresh(id: UUID, origin: String, key: T3DPoPKey) async {
        while !Task.isCancelled {
            guard let remote = service?.remote(id) else { return }
            let wait = max(60, (remote.expiresAt ?? Date()).timeIntervalSinceNow - 300)
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            if Task.isCancelled { return }
            guard var current = service?.remote(id) else { return }
            if case .success(let access) = await T3Auth.renew(origin: origin, token: current.token, key: key) {
                current.token = access.token
                current.expiresAt = access.expiresAt
                service?.storeRenewed(current)
            }
        }
    }

    private func reset() {
        guard state.loaded else { return }
        state = T3ShellState()
        onChange()
    }

    private func resolveOrigin() -> String? {
        switch source {
        case .remote(_, let origin): return origin
        case .local: return T3LocalSession.runningOrigin()
        }
    }

    private func host(_ origin: String) -> String { URL(string: origin)?.host ?? origin }
}

// MARK: - HTTP bits

private enum T3API {
    struct Descriptor: Decodable {
        var environmentId: String?
        var label: String?
        var orchestrationProtocolVersion: Int?
    }

    static func descriptor(origin: String) async -> Descriptor? {
        guard let url = URL(string: origin + "/.well-known/t3/environment") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(Descriptor.self, from: data)
    }
}

// MARK: - The socket

private enum T3Socket {
    enum Result { case closed, unauthorized, incompatible, failed }

    enum Auth {
        /// A bearer session token, sent as `Authorization`.
        case bearer(String)
        /// A ticket for a DPoP-bound session, with a proof for this upgrade.
        case ticket(String, T3DPoPKey)
    }

    /// Runs one subscription until the socket ends. `apply` gets each stream item.
    @MainActor
    static func run(origin: String, auth: Auth,
                    apply: @escaping @MainActor (T3ShellStreamItem) -> T3ShellState.Outcome) async -> Result {
        guard var comps = URLComponents(string: origin) else { return .failed }
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        comps.path = "/ws"
        comps.queryItems = [URLQueryItem(name: "orchestrationProtocol", value: String(t3OrchestrationProtocol)),
                            URLQueryItem(name: "frameParts", value: "1")]
        if case .ticket(let ticket, _) = auth { comps.queryItems?.append(URLQueryItem(name: "wsTicket", value: ticket)) }
        guard let url = comps.url else { return .failed }
        var req = URLRequest(url: url)
        switch auth {
        case .bearer(let token):
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .ticket(let ticket, let key):
            // The server checks the proof against the HTTP URL it sees for the upgrade.
            guard let httpURL = URL(string: origin + "/ws"),
                  let proof = try? key.proof(method: "GET", url: httpURL, token: ticket) else { return .failed }
            req.setValue(proof, forHTTPHeaderField: "DPoP")
        }

        let task = URLSession.shared.webSocketTask(with: req)
        task.maximumMessageSize = 32 * 1024 * 1024
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }

        var lastMessage = Date()
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if Task.isCancelled { return }
                if Date().timeIntervalSince(lastMessage) > 60 { task.cancel(with: .goingAway, reason: nil); return }
                try? await task.send(.string(T3RPC.ping))
            }
        }
        defer { heartbeat.cancel() }

        do {
            try await task.send(.string(T3RPC.subscribeShell()))
            var assembler = T3FrameAssembler()
            while true {
                let message = try await task.receive()
                lastMessage = Date()
                let text: String
                switch message {
                case .string(let s): text = s
                case .data(let d): text = String(decoding: d, as: UTF8.self)
                @unknown default: continue
                }
                guard let full = assembler.feed(text) else { continue }
                for m in try T3RPC.decode(full) {
                    switch m._tag {
                    case "Chunk":
                        if let id = m.requestId { try? await task.send(.string(T3RPC.ack(id))) }
                        for item in m.values ?? [] where apply(item) == .resubscribe { return .closed }
                    case "Exit", "Defect":
                        return .closed
                    default:
                        break           // Pong and anything newer
                    }
                }
            }
        } catch {
            switch (task.response as? HTTPURLResponse)?.statusCode {
            case 401, 403: return .unauthorized
            case 426: return .incompatible
            default: return task.response == nil ? .failed : .closed
            }
        }
    }
}

// MARK: - Local server and its token

/// The local T3 Code server, and a read-only session the app issues itself with
/// the `t3` CLI, so there is nothing to set up or renew by hand.
enum T3LocalSession {
    private struct Saved: Codable {
        var sessionId: String
        var token: String
        var expiresAt: Date
    }

    private static var home: URL {
        if let h = ProcessInfo.processInfo.environment["T3CODE_HOME"], !h.isEmpty { return URL(fileURLWithPath: h) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3")
    }
    private static var cli: URL { home.appendingPathComponent("bin/t3") }
    private static var savedURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("XeneonToolbox/t3-local-session.json")
    }

    /// The running local server's origin, from T3's runtime file.
    static func runningOrigin() -> String? {
        let url = home.appendingPathComponent("userdata/server-runtime.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let origin = obj["origin"] as? String else { return nil }
        if let pid = obj["pid"] as? Int32, kill(pid, 0) != 0, errno == ESRCH { return nil }   // stale file
        return origin
    }

    /// A valid token, reusing the saved one until a day before it expires.
    static func token() async -> String? {
        if let s = load(), s.expiresAt.timeIntervalSinceNow > 86_400 { return s.token }
        let previous = load()
        guard let issued = await issue() else { return previous?.token }
        save(issued)
        if let old = previous?.sessionId, old != issued.sessionId { revoke(old) }
        return issued.token
    }

    /// Forget the saved token (the server refused it).
    static func discard() {
        if let url = savedURL { try? FileManager.default.removeItem(at: url) }
    }

    private static func load() -> Saved? {
        guard let url = savedURL, let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return try? d.decode(Saved.self, from: data)
    }

    private static func save(_ s: Saved) {
        guard let url = savedURL else { return }
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        if let data = try? e.encode(s) { T3PrivateFile.write(data, to: url) }
    }

    private static func issue() async -> Saved? {
        guard FileManager.default.isExecutableFile(atPath: cli.path) else { return nil }
        let out = await runCLI(["auth", "session", "issue", "--scope", "orchestration:read",
                                "--ttl", "30d", "--label", "Xeneon Toolbox", "--json"])
        guard let out, let start = out.firstIndex(of: "{"),
              let obj = try? JSONSerialization.jsonObject(with: Data(out[start...].utf8)) as? [String: Any],
              let id = obj["sessionId"] as? String, let token = obj["token"] as? String else { return nil }
        let expires = (obj["expiresAt"] as? String).flatMap { T3ThreadFeed.parseDate($0) }
            ?? Date().addingTimeInterval(30 * 86_400)
        return Saved(sessionId: id, token: token, expiresAt: expires)
    }

    private static func revoke(_ sessionId: String) {
        Task.detached { _ = await runCLI(["auth", "session", "revoke", sessionId]) }
    }

    private static func runCLI(_ args: [String]) async -> String? {
        let path = cli
        return await Task.detached { () -> String? in
            let p = Process()
            p.executableURL = path
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
        }.value
    }
}
