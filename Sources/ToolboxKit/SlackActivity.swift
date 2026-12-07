import CommonCrypto
import Foundation

// What the Slack tile needs to show the messages you missed, using the
// session of the Slack desktop app (no token to paste):
// - each workspace's `xoxc` token sits in the app's localStorage (`localConfig_v2`);
// - the `d` cookie that goes with it is in the app's cookie database,
//   encrypted with the "Slack Safe Storage" key from the keychain;
// - Slack's Activity feed (`activity.feed`) lists exactly what its red badge
//   counts, but only as references (conversation and timestamp), so the text
//   of each message is read separately.
// Everything here is Slack's internal format, so it decodes leniently.

/// One signed-in workspace of the Slack desktop app.
public struct SlackTeamSession: Equatable, Sendable {
    public var id: String          // T…
    public var name: String
    public var userId: String      // U…, the signed-in user
    public var apiBase: URL        // https://<domain>.slack.com/api/
    public var token: String       // xoxc-…
    public var iconURL: URL?

    public enum Parse {
        /// The workspaces in `localConfig_v2`, in Slack's sidebar order.
        public static func teams(localConfig: String) -> [SlackTeamSession] {
            guard let root = try? JSONSerialization.jsonObject(with: Data(localConfig.utf8)) as? [String: Any],
                  let teams = root["teams"] as? [String: Any] else { return [] }
            let order = root["orderedTeamIds"] as? [String] ?? []
            let list: [SlackTeamSession] = teams.compactMap { key, value in
                guard let t = value as? [String: Any],
                      let token = t["token"] as? String, token.hasPrefix("xoxc-"),
                      let userId = t["user_id"] as? String else { return nil }
                let id = t["id"] as? String ?? key
                let domain = t["domain"] as? String
                let base = (t["url"] as? String).flatMap(URL.init(string:))
                    ?? domain.flatMap { URL(string: "https://\($0).slack.com/") }
                guard let base, base.host != nil else { return nil }
                let icon = t["icon"] as? [String: Any] ?? [:]
                let iconText = (icon["image_88"] ?? icon["image_68"] ?? icon["image_44"]) as? String
                return SlackTeamSession(
                    id: id, name: t["name"] as? String ?? domain ?? id, userId: userId,
                    apiBase: base.appendingPathComponent("api", isDirectory: true), token: token,
                    iconURL: iconText.flatMap(URL.init(string:)))
            }
            return list.sorted {
                let a = order.firstIndex(of: $0.id) ?? Int.max, b = order.firstIndex(of: $1.id) ?? Int.max
                return (a, $0.name) < (b, $1.name)
            }
        }
    }
}

/// Chromium's cookie encryption on macOS: AES-128-CBC with a key derived from
/// the app's "Safe Storage" keychain password. Since cookie database version
/// 24, the plain text starts with the SHA-256 of the cookie's host.
public enum SlackCookieCrypto {
    public static func decrypt(_ encrypted: Data, password: Data, databaseVersion: Int) -> String? {
        guard encrypted.count > 3, encrypted.prefix(3) == Data("v10".utf8),
              let key = key(password) else { return nil }
        guard var plain = aes(Data(encrypted.dropFirst(3)), key: key, operation: CCOperation(kCCDecrypt)) else { return nil }
        if databaseVersion >= 24 {
            guard plain.count >= 32 else { return nil }
            plain = Data(plain.dropFirst(32))
        }
        guard let text = String(data: plain, encoding: .utf8), !text.isEmpty else { return nil }
        return text
    }

    /// The keychain accounts that may hold the "Slack Safe Storage" key, the
    /// likely one first: the App Store build lives in its sandbox container.
    public static func keychainAccounts(appDirectory: URL) -> [String] {
        let appStore = appDirectory.path.contains("/Library/Containers/com.tinyspeck.slackmacgap/")
        return appStore ? ["Slack App Store Key", "Slack Key"] : ["Slack Key", "Slack App Store Key"]
    }

    /// The reverse, for tests.
    static func encrypt(_ value: String, password: Data, hostDigest: Data?) -> Data? {
        guard let key = key(password) else { return nil }
        let plain = (hostDigest ?? Data()) + Data(value.utf8)
        return aes(plain, key: key, operation: CCOperation(kCCEncrypt)).map { Data("v10".utf8) + $0 }
    }

    static func key(_ password: Data) -> Data? {
        var key = Data(count: kCCKeySizeAES128)
        let salt = Data("saltysalt".utf8)
        let status = key.withUnsafeMutableBytes { k in
            password.withUnsafeBytes { p in
                salt.withUnsafeBytes { s in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         p.baseAddress?.assumingMemoryBound(to: CChar.self), password.count,
                                         s.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                         k.baseAddress?.assumingMemoryBound(to: UInt8.self), kCCKeySizeAES128)
                }
            }
        }
        return status == kCCSuccess ? key : nil
    }

    static func aes(_ input: Data, key: Data, operation: CCOperation) -> Data? {
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var out = Data(count: input.count + kCCBlockSizeAES128)
        let outCapacity = out.count
        var moved = 0
        let status = out.withUnsafeMutableBytes { o in
            input.withUnsafeBytes { i in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, key.count, v.baseAddress,
                                i.baseAddress, input.count, o.baseAddress, outCapacity, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return out.prefix(moved)
    }

    /// The value for a `Cookie` header. The database usually keeps it
    /// URL-encoded already; encode it when it is not.
    public static func headerValue(_ raw: String) -> String {
        if raw.contains("%") { return raw }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }
}

/// One unread entry of Slack's Activity feed: what Slack's red badge counts.
public struct SlackActivityRef: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case mention        // @you
        case groupMention   // @a-group-you-are-in
        case broadcast      // @here, @channel, @everyone
        case keyword        // a keyword from your notification settings
        case dm
        case botDM
        case channel        // a channel you follow closely
        case thread
        case reaction
        case reminder
        case other
    }

    public var key: String
    public var kind: Kind
    public var channelId: String
    public var ts: String              // the message to show
    public var threadTs: String?
    public var unreadCount: Int
    public var date: Date
    public var reactionName: String?
    public var reactionUserId: String?

    /// Mentions of you or of one of your groups come first.
    public var isPriority: Bool { kind == .mention || kind == .groupMention }
}

public enum SlackActivityFeed {
    /// Every type the Slack app asks for in its Activity view.
    public static let types = [
        "thread_v2", "message_reaction", "internal_channel_invite", "bot_dm_bundle", "at_user", "at_user_group",
        "at_channel", "at_everyone", "keyword", "list_record_edited", "list_record_assigned", "list_user_mentioned",
        "list_todo_notification", "list_approval_request", "list_approval_reviewed", "channel", "dm",
        "saved_reminder", "unjoined_channel_mention",
    ].joined(separator: ",")

    public enum Result: Equatable {
        case items([SlackActivityRef])
        case unauthorized
        case invalid
    }

    /// The unread entries, mentions of you or your groups first, then newest first.
    public static func parse(_ data: Data) -> Result {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .invalid }
        if root["ok"] as? Bool != true { return SlackAPI.isAuthError(root) ? .unauthorized : .invalid }
        guard let items = root["items"] as? [[String: Any]] else { return .invalid }
        return .items(sorted(items.compactMap(ref)))
    }

    public static func sorted(_ refs: [SlackActivityRef]) -> [SlackActivityRef] {
        refs.sorted {
            if $0.isPriority != $1.isPriority { return $0.isPriority }
            return $0.date > $1.date
        }
    }

    static func ref(_ entry: [String: Any]) -> SlackActivityRef? {
        guard entry["is_unread"] as? Bool == true, entry["is_archived"] as? Bool != true,
              let item = entry["item"] as? [String: Any], let type = item["type"] as? String else { return nil }
        let payload = (item["bundle_info"] as? [String: Any])?["payload"] as? [String: Any] ?? [:]
        var channel: String?, ts: String?, threadTs: String?
        var count = (item["bundle_info"] as? [String: Any]).flatMap { int($0["unread_count"]) } ?? 1

        if let m = item["message"] as? [String: Any] {
            channel = m["channel"] as? String; ts = m["ts"] as? String; threadTs = m["thread_ts"] as? String
        } else if let m = payload["message"] as? [String: Any] {
            channel = m["channel"] as? String; ts = m["ts"] as? String; threadTs = m["thread_ts"] as? String
        } else if let t = payload["thread_entry"] as? [String: Any] {
            channel = t["channel_id"] as? String; ts = t["latest_ts"] as? String; threadTs = t["thread_ts"] as? String
            count = int(t["unread_msg_count"]) ?? count
        } else if let e = (payload["channel_entry"] ?? payload["dm_entry"]) as? [String: Any],
                  let m = e["latest_message"] as? [String: Any] {
            channel = m["channel"] as? String; ts = m["ts"] as? String
            count = int(e["unread_msg_count"]) ?? count
        } else if let r = item["saved_reminder_payload"] as? [String: Any] {
            channel = r["item_id"] as? String; ts = (r["message_timestamp"] ?? r["item_id_2"]) as? String
        }
        guard let channel, let ts, !channel.isEmpty, !ts.isEmpty else { return nil }
        let reaction = item["reaction"] as? [String: Any]
        let feedDate = (entry["feed_ts"] as? String).flatMap(SlackAPI.date)
        return SlackActivityRef(
            key: entry["key"] as? String ?? "\(type):\(channel):\(ts)",
            kind: kind(type), channelId: channel, ts: ts, threadTs: threadTs == ts ? nil : threadTs,
            unreadCount: max(1, count), date: SlackAPI.date(ts) ?? feedDate ?? .distantPast,
            reactionName: reaction?["name"] as? String, reactionUserId: reaction?["user"] as? String)
    }

    static func kind(_ type: String) -> SlackActivityRef.Kind {
        switch type {
        case "at_user", "unjoined_channel_mention", "list_user_mentioned": return .mention
        case "at_user_group": return .groupMention
        case "at_channel", "at_everyone": return .broadcast
        case "keyword": return .keyword
        case "dm": return .dm
        case "bot_dm_bundle": return .botDM
        case "channel": return .channel
        case "thread_v2": return .thread
        case "message_reaction": return .reaction
        case "saved_reminder": return .reminder
        default: return .other
        }
    }

    static func int(_ value: Any?) -> Int? {
        switch value {
        case let n as Int: return n
        case let n as Double: return Int(n)
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s)
        default: return nil
        }
    }
}

/// A message read with `conversations.history` or `conversations.replies`.
public struct SlackMessage: Equatable, Sendable {
    public var ts: String
    public var text: String
    public var userId: String?
    /// Bots and integrations name themselves in the message.
    public var botName: String?
    public var botIconURL: URL?
}

/// A person, from `users.info`.
public struct SlackPerson: Equatable, Sendable {
    public var name: String
    public var avatarURL: URL?
}

/// A conversation, from `conversations.info`.
public struct SlackConversation: Equatable, Sendable {
    public var name: String?        // channels only
    public var imUserId: String?    // direct messages only
    public var isMultiPersonDM: Bool
}

public enum SlackAPI {
    static func isAuthError(_ root: [String: Any]) -> Bool {
        ["invalid_auth", "not_authed", "account_inactive", "token_revoked", "token_expired"]
            .contains(root["error"] as? String ?? "")
    }

    /// A Slack timestamp ("1796672477.069899") as a date.
    public static func date(_ ts: String) -> Date? {
        Double(ts).map { Date(timeIntervalSince1970: $0) }
    }

    public enum Failure: Error, Equatable { case unauthorized, invalid }

    static func root(_ data: Data) -> Swift.Result<[String: Any], Failure> {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .failure(.invalid) }
        if root["ok"] as? Bool != true { return .failure(isAuthError(root) ? .unauthorized : .invalid) }
        return .success(root)
    }

    /// The message with timestamp `ts` in a history or replies answer. A
    /// replies answer also holds the thread's first message.
    public static func message(_ data: Data, ts: String) -> Swift.Result<SlackMessage?, Failure> {
        root(data).map { root in
            let list = root["messages"] as? [[String: Any]] ?? []
            guard let m = list.first(where: { $0["ts"] as? String == ts }) else { return nil }
            let bot = m["bot_profile"] as? [String: Any]
            let icons = (bot?["icons"] ?? m["icons"]) as? [String: Any]
            let icon = (icons?["image_48"] ?? icons?["image_72"] ?? icons?["image_36"]) as? String
            var text = m["text"] as? String ?? ""
            if text.isEmpty, let files = m["files"] as? [[String: Any]], let name = files.first?["name"] as? String {
                text = "📎 \(name)"
            }
            if text.isEmpty, let att = (m["attachments"] as? [[String: Any]])?.first {
                text = (att["fallback"] ?? att["text"] ?? att["title"]) as? String ?? ""
            }
            return SlackMessage(ts: ts, text: text, userId: m["user"] as? String,
                                botName: (bot?["name"] ?? m["username"]) as? String,
                                botIconURL: icon.flatMap(URL.init(string:)))
        }
    }

    public static func person(_ data: Data) -> Swift.Result<SlackPerson, Failure> {
        root(data).flatMap { root in
            guard let user = root["user"] as? [String: Any] else { return .failure(.invalid) }
            let profile = user["profile"] as? [String: Any] ?? [:]
            let names = [profile["display_name"], profile["real_name"], user["real_name"], user["name"]]
            let name = names.compactMap { $0 as? String }.first { !$0.isEmpty } ?? "Someone"
            let avatar = (profile["image_72"] ?? profile["image_48"]) as? String
            return .success(SlackPerson(name: name, avatarURL: avatar.flatMap(URL.init(string:))))
        }
    }

    public static func conversation(_ data: Data) -> Swift.Result<SlackConversation, Failure> {
        root(data).flatMap { root in
            guard let c = root["channel"] as? [String: Any] else { return .failure(.invalid) }
            let isIM = c["is_im"] as? Bool == true
            return .success(SlackConversation(
                name: isIM ? nil : c["name"] as? String,
                imUserId: isIM ? c["user"] as? String : nil,
                isMultiPersonDM: c["is_mpim"] as? Bool == true))
        }
    }

    /// `rtm.connect`: the WebSocket address.
    public static func socketURL(_ data: Data) -> Swift.Result<URL, Failure> {
        root(data).flatMap { root in
            guard let text = root["url"] as? String, let url = URL(string: text) else { return .failure(.invalid) }
            return .success(url)
        }
    }
}

/// Slack's message markup as plain text for a two-line preview.
public enum SlackText {
    public enum Reference: Equatable, Sendable {
        case user(String), channel(String), group(String)
    }

    /// `name` resolves a reference Slack wrote without a label.
    public static func plain(_ text: String, name: (Reference) -> String?) -> String {
        var out = ""
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "<") {
            out += rest[..<open]
            guard let close = rest[open...].firstIndex(of: ">") else { out += rest[open...]; rest = ""; break }
            out += token(String(rest[rest.index(after: open)..<close]), name: name)
            rest = rest[rest.index(after: close)...]
        }
        out += rest
        let unescaped = out.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
        return emoji(unescaped).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func token(_ inner: String, name: (Reference) -> String?) -> String {
        let parts = inner.split(separator: "|", maxSplits: 1).map(String.init)
        let target = parts.first ?? "", label = parts.count > 1 ? parts[1] : nil
        if target.hasPrefix("@") {
            let id = String(target.dropFirst())
            return "@" + (label ?? name(.user(id)) ?? "someone")
        }
        if target.hasPrefix("#") {
            let id = String(target.dropFirst())
            return "#" + (label ?? name(.channel(id)) ?? "channel")
        }
        if target.hasPrefix("!subteam^") {
            let id = String(target.dropFirst("!subteam^".count))
            if let label { return label.hasPrefix("@") ? label : "@" + label }
            return "@" + (name(.group(id)) ?? "team")
        }
        if target.hasPrefix("!") {
            let word = target.dropFirst().split(separator: "^").first.map(String.init) ?? ""
            if ["here", "channel", "everyone"].contains(word) { return "@" + word }
            return label ?? ""
        }
        return label ?? target.replacingOccurrences(of: "mailto:", with: "")
    }

    /// The emoji Slack's messages use most, as characters. Others stay as `:name:`.
    static let emojiNames: [String: String] = [
        "white_check_mark": "✅", "heavy_check_mark": "✔️", "x": "❌", "warning": "⚠️", "eyes": "👀",
        "pray": "🙏", "tada": "🎉", "rocket": "🚀", "fire": "🔥", "thumbsup": "👍", "+1": "👍",
        "thumbsdown": "👎", "-1": "👎", "smile": "😄", "slightly_smiling_face": "🙂", "joy": "😂",
        "sweat_smile": "😅", "thinking_face": "🤔", "wave": "👋", "heart": "❤️", "point_right": "👉",
        "raised_hands": "🙌", "clap": "👏", "bulb": "💡", "memo": "📝", "rotating_light": "🚨",
        "red_circle": "🔴", "large_green_circle": "🟢", "white_circle": "⚪", "100": "💯", "ok_hand": "👌",
        "wink": "😉", "grin": "😁", "sob": "😭", "muscle": "💪", "calendar": "📅", "link": "🔗",
        "hourglass_flowing_sand": "⏳", "speech_balloon": "💬", "question": "❓", "exclamation": "❗",
    ]

    static func emoji(_ text: String) -> String {
        guard text.contains(":") else { return text }
        var out = "", i = text.startIndex
        while i < text.endIndex {
            if text[i] == ":", let end = text[text.index(after: i)...].firstIndex(of: ":") {
                let name = String(text[text.index(after: i)..<end])
                let replacement = name.hasPrefix("skin-tone-") ? "" : emojiNames[name]
                if let replacement {
                    out += replacement
                    i = text.index(after: end)
                    continue
                }
            }
            out.append(text[i])
            i = text.index(after: i)
        }
        return out
    }
}

/// Slack's real-time WebSocket (`rtm.connect`). The tile does not keep its
/// data: it only watches for events that may change the Activity list.
public enum SlackRealtime {
    public enum Event: Equatable {
        case hello
        case goodbye
        /// The Activity list may have changed: load it again.
        case activityMayHaveChanged
        case other
    }

    static let refreshTypes: Set<String> = [
        "channel_marked", "im_marked", "group_marked", "mpim_marked", "thread_marked", "update_thread_state",
        "activity", "badge_counts_updated", "message_deleted", "im_close",
    ]

    /// `watched` holds the conversations shown on the tile: a change in one of them refreshes it.
    public static func classify(_ text: String, userId: String, watched: Set<String>) -> Event {
        guard let data = text.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String else { return .other }
        switch type {
        case "hello": return .hello
        case "goodbye": return .goodbye
        case _ where refreshTypes.contains(type): return .activityMayHaveChanged
        case "reaction_added", "reaction_removed":
            return event["item_user"] as? String == userId ? .activityMayHaveChanged : .other
        case "message":
            let channel = event["channel"] as? String ?? ""
            if channel.hasPrefix("D") || watched.contains(channel) || event["thread_ts"] != nil { return .activityMayHaveChanged }
            if event["user"] as? String == userId { return .other }
            let body = event["text"] as? String ?? ""
            let marks = ["<@\(userId)", "<!subteam^", "<!here", "<!channel", "<!everyone"]
            return marks.contains(where: body.contains) ? .activityMayHaveChanged : .other
        default: return .other
        }
    }

    public static func ping(id: Int) -> String { #"{"id":\#(id),"type":"ping"}"# }
}

/// One missed message as the tile shows it.
public struct SlackMissedMessage: Equatable, Identifiable, Sendable {
    public var id: String
    public var teamId: String
    public var teamName: String
    public var teamIconURL: URL?
    public var kind: SlackActivityRef.Kind
    public var author: String
    public var avatarURL: URL?
    /// Where it was said: "#channel", "Direct message", "Thread in #channel"…
    public var place: String
    public var text: String
    public var date: Date
    public var unreadCount: Int
    public var link: URL?

    public init(id: String, teamId: String, teamName: String, teamIconURL: URL?, kind: SlackActivityRef.Kind,
                author: String, avatarURL: URL?, place: String, text: String, date: Date, unreadCount: Int, link: URL?) {
        self.id = id; self.teamId = teamId; self.teamName = teamName; self.teamIconURL = teamIconURL
        self.kind = kind; self.author = author; self.avatarURL = avatarURL; self.place = place
        self.text = text; self.date = date; self.unreadCount = unreadCount; self.link = link
    }

    public var isPriority: Bool { kind == .mention || kind == .groupMention }

    public static func link(team: String, channel: String, ts: String, threadTs: String?) -> URL? {
        var c = URLComponents()
        c.scheme = "slack"
        c.host = "channel"
        c.queryItems = [URLQueryItem(name: "team", value: team), URLQueryItem(name: "id", value: channel),
                        URLQueryItem(name: "message", value: threadTs ?? ts)]
        if let threadTs { c.queryItems?.append(URLQueryItem(name: "thread_ts", value: threadTs)) }
        return c.url
    }

    /// The line under the author: where the message was written.
    public static func place(kind: SlackActivityRef.Kind, conversation: SlackConversation?, isThread: Bool) -> String {
        let channel = conversation?.name.map { "#" + $0 }
        let isDM = conversation?.imUserId != nil || conversation?.isMultiPersonDM == true
        switch kind {
        case .mention: return channel.map { "Mentioned you in \($0)" } ?? "Mentioned you"
        case .groupMention: return channel.map { "Mentioned your team in \($0)" } ?? "Mentioned your team"
        case .reaction: return channel.map { "Reacted in \($0)" } ?? "Reacted to your message"
        case .reminder: return "Reminder"
        case .dm, .botDM: return "Direct message"
        default:
            if isThread { return isDM ? "Thread in a direct message" : channel.map { "Thread in \($0)" } ?? "Thread" }
            if isDM { return "Direct message" }
            return channel ?? "Channel"
        }
    }
}
