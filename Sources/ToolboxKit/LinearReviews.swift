import Foundation

// The Linear tile shows the same list as Linear › Reviews › Needs your review.
// Linear builds that list in its client, so the tile rebuilds it from Linear's
// own (undocumented) API, signed in with the session of the Linear desktop app:
// open pull requests where the viewer's review is pending, minus the ones the
// viewer snoozed or opened, filtered with the filter saved in the Reviews view. Linear's
// sync WebSocket only tells the tile when to load the list again.

/// One pull request that waits on the viewer's review.
public struct LinearReview: Equatable, Identifiable, Sendable {
    public var id: String               // Linear's slug id
    public var title: String
    public var number: Int?
    public var repository: String
    public var authorName: String?
    public var authorAvatarURL: URL?
    /// What Linear's author filter compares: the user id, or
    /// `__externalAuthor__:<id>` for a GitHub account with no Linear user.
    public var authorKey: String?
    public var openedAt: Date?
    public var updatedAt: Date?
    /// GitHub checks: pending, success, failure (nil when the repo has none).
    public var checkStatus: String?
    public var appURL: URL?
    public var githubURL: URL?

    public init(id: String, title: String, number: Int? = nil, repository: String = "", authorName: String? = nil,
                authorAvatarURL: URL? = nil, authorKey: String? = nil, openedAt: Date? = nil, updatedAt: Date? = nil,
                checkStatus: String? = nil, appURL: URL? = nil, githubURL: URL? = nil) {
        self.id = id; self.title = title; self.number = number; self.repository = repository
        self.authorName = authorName; self.authorAvatarURL = authorAvatarURL; self.authorKey = authorKey
        self.openedAt = openedAt; self.updatedAt = updatedAt; self.checkStatus = checkStatus
        self.appURL = appURL; self.githubURL = githubURL
    }

    /// A conventional-commit title split like Linear shows it:
    /// "feat: MIG-1 - Do it" → ("feat", "MIG-1 - Do it").
    public var titleParts: (kind: String?, text: String) {
        guard let colon = title.firstIndex(of: ":") else { return (nil, title) }
        let kind = title[..<colon]
        let isKind = !kind.isEmpty && kind.count <= 24 && kind.allSatisfy { $0.isLetter || $0 == "(" || $0 == ")" || $0 == "-" || $0 == "!" }
        guard isKind else { return (nil, title) }
        let rest = title[title.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? (nil, title) : (String(kind), rest)
    }
}

/// Who is signed in to the Linear desktop app, from its `ApplicationStore`.
public struct LinearSession: Equatable, Sendable {
    public var userId: String
    public var userAccountId: String
    /// The workspace's URL key, e.g. "gaiia" in linear.app/gaiia.
    public var urlKey: String

    public init(userId: String, userAccountId: String, urlKey: String) {
        self.userId = userId; self.userAccountId = userAccountId; self.urlKey = urlKey
    }

    public static func parse(applicationStore json: String) -> LinearSession? {
        guard let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let userId = root["currentUserId"] as? String,
              let accountId = root["currentUserAccountId"] as? String,
              let accounts = root["userAccounts"] as? [String: Any],
              let account = accounts[accountId] as? [String: Any],
              let users = account["users"] as? [[String: Any]],
              let user = users.first(where: { $0["id"] as? String == userId }) ?? users.first,
              let org = user["organization"] as? [String: Any],
              let urlKey = org["urlKey"] as? String else { return nil }
        return LinearSession(userId: userId, userAccountId: accountId, urlKey: urlKey)
    }

    /// The localStorage key of the filter saved in Reviews › To review. The
    /// number after `filter_` is a format version; the highest one wins.
    public func reviewsFilterKey(among keys: some Sequence<String>) -> String? {
        let suffix = "_/\(urlKey)/reviews_\(userId)_me"
        return keys.filter { $0.hasPrefix("filter_") && $0.hasSuffix(suffix) }
            .max { version($0, suffix) < version($1, suffix) }
    }

    private func version(_ key: String, _ suffix: String) -> Int {
        Int(key.dropFirst("filter_".count).dropLast(suffix.count)) ?? 0
    }
}

/// The filter saved in Linear's Reviews view. Linear stores it as JSON, for
/// example "Author is not renovate":
/// `{"and":[{"authorFilterValues":{"or":[{"every":{"nin":["__externalAuthor__:…"]}},{"length":{"eq":0}}]}}]}`.
/// Only the author field is understood; any other field is ignored and listed
/// in `unsupportedFields`, so the tile can say the list may be longer.
public struct LinearReviewFilter: Equatable, Sendable {
    indirect enum Condition: Equatable, Sendable {
        case all([Condition]), any([Condition])
        case author(ValueTest)
        case unsupported(String)
    }

    indirect enum ValueTest: Equatable, Sendable {
        case all([ValueTest]), any([ValueTest])
        case every(Comparison), some(Comparison)
        case count(Comparison)
        case unknown
    }

    enum Comparison: Equatable, Sendable {
        case isIn([String]), notIn([String]), equals(String), notEquals(String)
        case countEquals(Int), countGreater(Int), countLess(Int)
        case unknown
    }

    let root: Condition
    public let unsupportedFields: [String]

    public static func parse(_ json: String) -> LinearReviewFilter? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
        let root = condition(object)
        var unsupported: [String] = []
        collectUnsupported(root, into: &unsupported)
        return LinearReviewFilter(root: root, unsupportedFields: unsupported)
    }

    public func matches(_ review: LinearReview) -> Bool {
        Self.evaluate(root, review)
    }

    private static func condition(_ object: [String: Any]) -> Condition {
        var parts: [Condition] = []
        for (field, value) in object.sorted(by: { $0.key < $1.key }) {
            switch field {
            case "and": parts.append(.all((value as? [[String: Any]] ?? []).map(condition)))
            case "or": parts.append(.any((value as? [[String: Any]] ?? []).map(condition)))
            case "authorFilterValues": parts.append(.author(valueTest(value as? [String: Any] ?? [:])))
            default: parts.append(.unsupported(field))
            }
        }
        return parts.count == 1 ? parts[0] : .all(parts)
    }

    private static func valueTest(_ object: [String: Any]) -> ValueTest {
        var parts: [ValueTest] = []
        for (key, value) in object.sorted(by: { $0.key < $1.key }) {
            let nested = value as? [String: Any] ?? [:]
            switch key {
            case "and": parts.append(.all((value as? [[String: Any]] ?? []).map(valueTest)))
            case "or": parts.append(.any((value as? [[String: Any]] ?? []).map(valueTest)))
            case "every": parts.append(.every(comparison(nested)))
            case "some": parts.append(.some(comparison(nested)))
            case "length": parts.append(.count(comparison(nested)))
            default: parts.append(.unknown)
            }
        }
        return parts.count == 1 ? parts[0] : .all(parts)
    }

    private static func comparison(_ object: [String: Any]) -> Comparison {
        guard object.count == 1, let (op, value) = object.first else { return .unknown }
        let strings = (value as? [Any] ?? []).compactMap { ($0 as? String)?.removingPercentEncoding ?? ($0 as? String) }
        let string = (value as? String)?.removingPercentEncoding
        let number = value as? Int
        switch op {
        case "in": return .isIn(strings)
        case "nin": return .notIn(strings)
        case "eq": if let number { return .countEquals(number) }; return string.map(Comparison.equals) ?? .unknown
        case "neq": return string.map(Comparison.notEquals) ?? .unknown
        case "gt": return number.map(Comparison.countGreater) ?? .unknown
        case "lt": return number.map(Comparison.countLess) ?? .unknown
        default: return .unknown
        }
    }

    private static func collectUnsupported(_ c: Condition, into list: inout [String]) {
        switch c {
        case .all(let parts), .any(let parts): parts.forEach { collectUnsupported($0, into: &list) }
        case .unsupported(let field): if !list.contains(field) { list.append(field) }
        case .author: break
        }
    }

    private static func evaluate(_ c: Condition, _ r: LinearReview) -> Bool {
        switch c {
        case .all(let parts): return parts.allSatisfy { evaluate($0, r) }
        case .any(let parts): return parts.isEmpty || parts.contains { evaluate($0, r) }
        case .author(let test): return evaluate(test, r.authorKey.map { [$0] } ?? [])
        case .unsupported: return true
        }
    }

    private static func evaluate(_ t: ValueTest, _ values: [String]) -> Bool {
        switch t {
        case .all(let parts): return parts.allSatisfy { evaluate($0, values) }
        case .any(let parts): return parts.isEmpty || parts.contains { evaluate($0, values) }
        case .every(let c): return values.allSatisfy { compare(c, $0) }
        case .some(let c): return values.contains { compare(c, $0) }
        case .count(let c):
            switch c {
            case .countEquals(let n): return values.count == n
            case .countGreater(let n): return values.count > n
            case .countLess(let n): return values.count < n
            default: return true
            }
        case .unknown: return true
        }
    }

    private static func compare(_ c: Comparison, _ value: String) -> Bool {
        switch c {
        case .isIn(let list): return list.contains(value)
        case .notIn(let list): return !list.contains(value)
        case .equals(let s): return value == s
        case .notEquals(let s): return value != s
        default: return true
        }
    }
}

/// Linear's internal GraphQL API, as the web app calls it.
public enum LinearReviewsAPI {
    public static let endpoint = URL(string: "https://client-api.linear.app/graphql")!

    /// Open pull requests where the viewer's review is pending. The server
    /// filter keeps the answer small (one page, about 12 KB); `parse` applies
    /// the rest of Linear's rule.
    public static let query = """
    query XeneonReviews($userId: ID!, $after: String) {
      pullRequests(first: 100, after: $after, filter: {status: {nin: ["merged", "closed"]}, reviewerState: {userId: $userId, decision: pending}}) {
        pageInfo { hasNextPage endCursor }
        nodes {
          slugId title number url appUrl openedAt updatedAt checkStatus
          codeRepository { name }
          creator { id name avatarUrl }
          externalCreator { id name avatarUrl }
          viewerReviewState { currentDecision isReviewRequested }
          viewerState { snoozedAt snoozedUntilAt }
        }
      }
    }
    """

    public static func body(userId: String, after: String?) -> Data {
        var variables: [String: Any] = ["userId": userId]
        if let after { variables["after"] = after }
        return (try? JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])) ?? Data()
    }

    public enum Result: Equatable {
        case page(reviews: [LinearReview], nextCursor: String?)
        case unauthorized
        case invalid
    }

    /// One page of the answer, keeping only what Linear lists under
    /// "Needs your review": review requested, decision pending, not snoozed,
    /// and not opened by the viewer (`viewerId`).
    public static func parse(_ data: Data, viewerId: String? = nil, now: Date = Date()) -> Result {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .invalid }
        if let errors = root["errors"] as? [[String: Any]], !errors.isEmpty {
            let authError = errors.contains {
                let ext = $0["extensions"] as? [String: Any]
                return ext?["code"] as? String == "AUTHENTICATION_ERROR" || ext?["type"] as? String == "authentication error"
            }
            return authError ? .unauthorized : .invalid
        }
        guard let data = root["data"] as? [String: Any],
              let connection = data["pullRequests"] as? [String: Any],
              let nodes = connection["nodes"] as? [[String: Any]] else { return .invalid }
        let pageInfo = connection["pageInfo"] as? [String: Any]
        let next = (pageInfo?["hasNextPage"] as? Bool == true) ? pageInfo?["endCursor"] as? String : nil
        let reviews = nodes.compactMap { review(from: $0, now: now) }
            .filter { viewerId == nil || $0.authorKey != viewerId }
        return .page(reviews: reviews, nextCursor: next)
    }

    static func review(from n: [String: Any], now: Date) -> LinearReview? {
        guard let slug = n["slugId"] as? String, let title = n["title"] as? String else { return nil }
        let state = n["viewerReviewState"] as? [String: Any]
        guard state?["currentDecision"] as? String == "pending", state?["isReviewRequested"] as? Bool == true else { return nil }
        if let viewer = n["viewerState"] as? [String: Any], viewer["snoozedAt"] is String {
            let until = date(viewer["snoozedUntilAt"])
            if until == nil || until! > now { return nil }
        }
        let creator = n["creator"] as? [String: Any]
        let external = n["externalCreator"] as? [String: Any]
        let authorKey: String? = (creator?["id"] as? String) ?? (external?["id"] as? String).map { "__externalAuthor__:\($0)" }
        let author = creator ?? external
        return LinearReview(
            id: slug, title: title, number: n["number"] as? Int,
            repository: (n["codeRepository"] as? [String: Any])?["name"] as? String ?? "",
            authorName: author?["name"] as? String,
            authorAvatarURL: (author?["avatarUrl"] as? String).flatMap(URL.init(string:)),
            authorKey: authorKey,
            openedAt: date(n["openedAt"]), updatedAt: date(n["updatedAt"]),
            checkStatus: n["checkStatus"] as? String,
            appURL: (n["appUrl"] as? String).flatMap(URL.init(string:)),
            githubURL: (n["url"] as? String).flatMap(URL.init(string:)))
    }

    static func date(_ value: Any?) -> Date? {
        guard let s = value as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    /// Newest first, like Linear's list sorted by open date.
    public static func sorted(_ reviews: [LinearReview]) -> [LinearReview] {
        reviews.sorted { ($0.openedAt ?? .distantPast) > ($1.openedAt ?? .distantPast) }
    }
}

/// Linear's sync WebSocket. The tile does not keep Linear's data: it only
/// watches for changes that may move the list, then loads it again.
public enum LinearSync {
    public static func url(for session: LinearSession) -> URL? {
        var c = URLComponents(string: "wss://sync.linear.app/")
        c?.queryItems = [URLQueryItem(name: "userAccountId", value: session.userAccountId),
                         URLQueryItem(name: "userId", value: session.userId)]
        return c?.url
    }

    /// The first message. Without the compression options, the server sends
    /// plain JSON that names each changed model.
    public static func handshake(for session: LinearSession, clientDatabaseId: String = UUID().uuidString.lowercased()) -> String {
        let object: [String: Any] = [
            "cmd": "hshk", "userId": session.userId, "userAccountId": session.userAccountId,
            "clientType": "web", "flagClient": "web", "supportsFeatureFlagPatches": true,
            "omitDisabledFeatureFlags": true, "flagsContextVersion": 0, "clientDatabaseId": clientDatabaseId,
            "protocolVersion": 3, "clientVersion": "1.97690.0",
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public enum Message: Equatable {
        /// A change to a pull request (or its review or snooze state) that names the viewer.
        case reviewsMayHaveChanged
        /// The server refused the session.
        case notSignedIn
        case other
    }

    /// Classifies one message without decoding it: messages reach 170 KB and
    /// arrive about twice a second, so a substring test is enough.
    public static func classify(_ text: String, userId: String) -> Message {
        if text.hasPrefix("{\"cmd\":\"noauth\"") { return .notSignedIn }
        guard text.contains("\"modelName\":\"PullRequest"), text.contains(userId) else { return .other }
        return .reviewsMayHaveChanged
    }

    /// The server marks plain JSON frames sent as binary with a leading 0.
    public static func text(fromBinary data: Data) -> String? {
        guard data.first == 0 else { return nil }
        return String(data: data.dropFirst(), encoding: .utf8)
    }
}
