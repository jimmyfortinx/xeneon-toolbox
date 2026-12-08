import Foundation

// The T3 Code thread feed, read the way T3 Code's own sidebar reads it: the
// `orchestration.subscribeShell` stream on the server's `/ws` Effect RPC socket.
// This is T3's internal protocol (orchestration protocol 2), not a public API,
// so everything here decodes leniently and the app reports a clear message
// when the server moves to a protocol it does not know.

/// The orchestration protocol this client speaks. The server answers HTTP 426
/// on `/ws` when it no longer supports it.
public let t3OrchestrationProtocol = 2

// MARK: - Shell model (subset of OrchestrationV2ThreadShell)

public struct T3ShellThread: Decodable, Equatable, Sendable {
    public struct PendingRequest: Decodable, Equatable, Sendable {
        public var kind: String?
    }
    public struct BackgroundTask: Decodable, Equatable, Sendable {
        public var kind: String?
        public var awaited: Bool?
    }
    public struct Lineage: Decodable, Equatable, Sendable {
        public var parentThreadId: String?
        public var relationshipToParent: String?
        public var sideChat: Bool?
        public var workflowStep: Bool?
    }
    public struct PullRequest: Decodable, Equatable, Sendable {
        public struct Snapshot: Decodable, Equatable, Sendable { public var state: String? }
        public var number: Int?
        public var snapshot: Snapshot?
    }

    public var id: String
    public var projectId: String?
    public var title: String?
    public var status: String?
    public var activityRunStatus: String?
    public var activeRunId: String?
    public var latestRunId: String?
    public var latestRunRequestedAt: String?
    public var latestRunStartedAt: String?
    public var latestRunCompletedAt: String?
    public var pendingRuntimeRequest: PendingRequest?
    public var blockedOnThreadWait: Bool?
    public var pendingBackgroundTasks: [BackgroundTask]?
    public var pendingGuestMessageCount: Int?
    public var interactionMode: String?
    public var hasActionableProposedPlan: Bool?
    public var lastVisitedAt: String?
    public var settledOverride: String?
    public var snoozedUntil: String?
    public var archivedAt: String?
    public var deletedAt: String?
    public var updatedAt: String?
    public var lineage: Lineage?
    public var pullRequests: [PullRequest]?
}

public struct T3ShellProject: Decodable, Equatable, Sendable {
    public var id: String
    public var title: String?
}

public struct T3ShellSnapshot: Decodable, Sendable {
    public var threads: [T3ShellThread]?
    public var projects: [T3ShellProject]?
}

/// One value of the `orchestration.subscribeShell` stream.
public struct T3ShellStreamItem: Decodable, Sendable {
    public var kind: String
    public var snapshot: T3ShellSnapshot?
    public var resolvedRepositoryIdentityRoots: [String]?
    public var location: String?
    public var thread: T3ShellThread?
    public var threadId: String?
    public var project: T3ShellProject?
    public var projectId: String?
}

// MARK: - Live state

/// The threads and projects of one environment, kept current by applying the
/// stream items in order.
public struct T3ShellState: Sendable {
    public private(set) var threads: [String: T3ShellThread] = [:]
    public private(set) var projects: [String: T3ShellProject] = [:]
    /// True once a full snapshot arrived.
    public private(set) var loaded = false

    public init() {}

    public enum Outcome: Equatable { case changed, unchanged, resubscribe }

    @discardableResult
    public mutating func apply(_ item: T3ShellStreamItem) -> Outcome {
        switch item.kind {
        case "snapshot":
            guard let snap = item.snapshot else { return .unchanged }
            if item.resolvedRepositoryIdentityRoots != nil {
                // A partial refresh of project identities: merge projects, keep threads.
                for p in snap.projects ?? [] { projects[p.id] = p }
                return .changed
            }
            threads = Dictionary((snap.threads ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
            projects = Dictionary((snap.projects ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
            loaded = true
            return .changed
        case "thread.updated":
            guard let t = item.thread else { return .unchanged }
            if item.location == "archive" { threads[t.id] = nil } else { threads[t.id] = t }
            return .changed
        case "thread.removed":
            guard let id = item.threadId, item.location != "archive" else { return .unchanged }
            threads[id] = nil
            return .changed
        case "project.updated":
            guard let p = item.project else { return .unchanged }
            projects[p.id] = p
            return .changed
        case "project.removed":
            guard let id = item.projectId else { return .unchanged }
            projects[id] = nil
            return .changed
        case "snapshot-required":
            return .resubscribe
        default:
            return .unchanged   // "synchronized" and kinds a newer server may add
        }
    }
}

// MARK: - What the tile shows

/// The sidebar's status icons that ask for attention. `nil` on a row means the
/// thread is done and already read but not settled.
public enum T3ThreadBadge: String, Sendable, Equatable {
    case approval, input, plan, woke, completed, failed
}

public struct T3ThreadRow: Identifiable, Equatable, Sendable {
    public var id: String { "\(environmentId)/\(threadId)" }
    public var environmentId: String
    public var environmentLabel: String
    public var threadId: String
    public var title: String
    public var project: String
    public var badge: T3ThreadBadge?
    public var updatedAt: Date?
    public var pullRequestNumber: Int?
    public var pullRequestOpen: Bool

    /// Opens the thread in the T3 Code desktop app (it registers `t3code://`).
    public var link: URL? {
        var c = URLComponents()
        c.scheme = "t3code"
        c.host = "threads"
        c.path = "/" + [environmentId, threadId]
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? $0 }
            .joined(separator: "/")
        return c.url
    }
}

public enum T3ThreadFeed {
    /// Threads worth the user's attention, newest first: top-level threads that
    /// are not running, settled, snoozed, archived or never started.
    public static func rows(_ state: T3ShellState, environmentId: String, environmentLabel: String,
                            now: Date = Date()) -> [T3ThreadRow] {
        let all = Array(state.threads.values)
        let childRequests = subagentRequests(all)
        var rows: [T3ThreadRow] = []
        for t in all where isCandidate(t, now: now) {
            guard case .visible(let badge) = presentation(t, childRequest: childRequests[t.id], now: now) else { continue }
            let pr = preferredPullRequest(t.pullRequests)
            rows.append(T3ThreadRow(
                environmentId: environmentId,
                environmentLabel: environmentLabel,
                threadId: t.id,
                title: (t.title?.isEmpty == false ? t.title : nil) ?? "Untitled",
                project: t.projectId.flatMap { state.projects[$0]?.title } ?? "",
                badge: badge,
                updatedAt: date(t.updatedAt),
                pullRequestNumber: pr?.number,
                pullRequestOpen: pr.map { isOpen($0) } ?? false))
        }
        return sorted(rows)
    }

    public static func sorted(_ rows: [T3ThreadRow]) -> [T3ThreadRow] {
        rows.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
    }

    static func isListed(_ t: T3ShellThread) -> Bool {
        let l = t.lineage
        return l?.relationshipToParent != "subagent" && l?.sideChat != true && l?.workflowStep != true
    }

    static func isCandidate(_ t: T3ShellThread, now: Date) -> Bool {
        guard isListed(t), t.archivedAt == nil, t.deletedAt == nil else { return false }
        guard t.settledOverride != "settled" else { return false }
        guard t.latestRunId != nil else { return false }             // never started
        if let until = date(t.snoozedUntil), until > now { return false }
        return true
    }

    enum Presentation: Equatable { case hidden, visible(T3ThreadBadge?) }

    /// Mirrors the order of T3 Code's sidebar status (Sidebar.logic, `Ct`).
    /// Working, connecting and waiting threads are hidden: the agent is busy.
    static func presentation(_ t: T3ShellThread, childRequest: String?, now: Date = Date()) -> Presentation {
        let kind = t.pendingRuntimeRequest?.kind
        let hasInput = kind == "user_input"
        let hasApproval = kind != nil && kind != "user_input" && kind != "auth_refresh"
        if hasApproval || childRequest == "approval" { return .visible(.approval) }
        if hasInput || childRequest == "user_input" { return .visible(.input) }
        if (t.pendingGuestMessageCount ?? 0) > 0 { return .visible(.input) }

        let awaited = awaitsBackground(t.pendingBackgroundTasks)
        let runtime: String? = (awaited && t.status != "failed") ? "idle"
            : (t.latestRunId == nil ? nil : (t.activityRunStatus ?? t.status))
        if let runtime, ["running", "waiting", "preparing", "starting", "queued"].contains(runtime) { return .hidden }
        if awaited { return .hidden }

        let runStatus = t.status == "idle" ? "completed" : (t.status ?? "completed")
        let terminal = ["completed", "interrupted", "failed", "cancelled", "rolled_back", "idle"].contains(t.status ?? "")
        let completedAt = t.latestRunCompletedAt ?? (terminal ? t.updatedAt : nil)
        let visited = date(t.lastVisitedAt)

        if runStatus == "failed" {
            let at = date(completedAt ?? t.latestRunStartedAt ?? t.latestRunRequestedAt)
            if visited == nil || at == nil || at! > visited! { return .visible(.failed) }
        }
        let active = ["preparing", "queued", "starting", "running", "waiting"]
        let runSettled = !active.contains(runStatus) && t.activeRunId != t.latestRunId
        if !hasInput, t.interactionMode == "plan", runSettled, t.hasActionableProposedPlan == true {
            return .visible(.plan)
        }
        // Woke from snooze: the snooze time passed and the thread was not opened
        // since (T3's `wokeAt` is `snoozedUntil` once it is in the past).
        if let wokeAt = date(t.snoozedUntil), wokeAt <= now, visited.map({ $0 < wokeAt }) ?? true {
            return .visible(.woke)
        }
        if runStatus != "interrupted", runStatus != "cancelled", let done = date(completedAt), let visited,
           done > visited {
            return .visible(.completed)
        }
        return .visible(nil)
    }

    static func awaitsBackground(_ tasks: [T3ShellThread.BackgroundTask]?) -> Bool {
        (tasks ?? []).contains { $0.awaited == true || $0.kind == "subagent" || $0.kind == "background_task" }
    }

    /// A subagent or side chat waiting on the user marks its listed ancestor.
    static func subagentRequests(_ threads: [T3ShellThread]) -> [String: String] {
        let byId = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        func isChild(_ t: T3ShellThread) -> Bool {
            t.lineage?.relationshipToParent == "subagent" || t.lineage?.sideChat == true
        }
        var out: [String: String] = [:]
        for t in threads {
            guard let kind = t.pendingRuntimeRequest?.kind, kind != "auth_refresh", isChild(t) else { continue }
            let request = kind == "user_input" ? "user_input" : "approval"
            var seen: Set<String> = [t.id]
            var parent = t.lineage?.parentThreadId
            while let p = parent, !seen.contains(p) {
                seen.insert(p)
                if out[p] != "approval" { out[p] = request }
                if let pt = byId[p], isChild(pt) { parent = pt.lineage?.parentThreadId } else { parent = nil }
            }
        }
        return out
    }

    static func isOpen(_ pr: T3ShellThread.PullRequest) -> Bool {
        let s = pr.snapshot?.state
        return s != "merged" && s != "closed"
    }

    /// The open pull request first, else the first one linked.
    static func preferredPullRequest(_ prs: [T3ShellThread.PullRequest]?) -> T3ShellThread.PullRequest? {
        let list = (prs ?? []).filter { $0.number != nil }
        return list.first(where: isOpen) ?? list.first
    }

    /// ISO 8601 with or without fractional seconds, as T3 sends them.
    public static func parseDate(_ s: String) -> Date? { date(s) }

    static func date(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

// MARK: - Effect RPC framing

public enum T3RPC {
    public static let shellRequestId = "1"

    public static func subscribeShell(id: String = shellRequestId) -> String {
        json([
            "_tag": "Request", "id": id, "tag": "orchestration.subscribeShell",
            "payload": ["omitIdleSubagents": true, "omitOlderSettled": true],
            "headers": [Any](),
        ])
    }
    public static func ack(_ requestId: String) -> String { json(["_tag": "Ack", "requestId": requestId]) }
    public static let ping = #"{"_tag":"Ping"}"#

    public struct Message: Decodable, Sendable {
        public var _tag: String
        public var requestId: String?
        public var values: [T3ShellStreamItem]?
    }

    /// One text frame holds one message or an array of them.
    public static func decode(_ text: String) throws -> [Message] {
        let data = Data(text.utf8)
        if text.first(where: { !$0.isWhitespace }) == "[" {
            return try JSONDecoder().decode([Message].self, from: data)
        }
        return [try JSONDecoder().decode(Message.self, from: data)]
    }

    private static func json(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// With `frameParts=1`, the server splits big text frames: every part but the
/// last starts with U+001E.
public struct T3FrameAssembler: Sendable {
    private var buffer = ""
    public init() {}

    /// Returns a complete message, or nil while parts are still arriving.
    public mutating func feed(_ frame: String) -> String? {
        if frame.hasPrefix("\u{1E}") {
            buffer += frame.dropFirst()
            return nil
        }
        defer { buffer = "" }
        return buffer + frame
    }
}
