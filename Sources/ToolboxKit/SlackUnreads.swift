import Foundation

// Slack's desktop app keeps a small state file next to its data
// (`storage/root-state.json`). It lists the signed-in workspaces and the
// unread counters the app shows on its Dock badge. Reading it needs no token,
// but it is Slack's internal format, so everything decodes leniently.

/// One signed-in Slack workspace and its unread counters.
public struct SlackWorkspaceUnreads: Equatable, Identifiable, Sendable {
    public var id: String               // team ID, e.g. T063SC7R83Y
    public var name: String
    public var domain: String
    public var iconURL: URL?
    public var order: Int
    /// Mentions and direct messages: the number on Slack's red badge.
    public var mentions: Int
    /// Other unread activity (channels with new messages).
    public var unreads: Int

    public var hasActivity: Bool { mentions > 0 || unreads > 0 }

    /// Opens this workspace in the Slack app.
    public var link: URL? { URL(string: "slack://open?team=\(id)") }
}

public enum SlackDesktopState {
    /// Where the state file can live: the Mac App Store build (sandboxed),
    /// then the build downloaded from slack.com.
    public static func candidateFiles(home: URL) -> [URL] {
        let appStore = home.appendingPathComponent("Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Application Support/Slack")
        let direct = home.appendingPathComponent("Library/Application Support/Slack")
        return [appStore, direct].map { $0.appendingPathComponent("storage/root-state.json") }
    }

    /// The state file to read among the candidates that exist: the most
    /// recently modified one. An old install can leave a stale file behind
    /// (an App Store build replaced by the slack.com build, or the reverse),
    /// so the first existing path is not always the live one. A file whose
    /// date is unknown counts as the oldest; ties keep the candidate order.
    public static func liveFile(among existing: [URL], modified: (URL) -> Date?) -> URL? {
        var best: (url: URL, date: Date)?
        for url in existing {
            let date = modified(url) ?? .distantPast
            if best == nil || date > best!.date { best = (url, date) }
        }
        return best?.url
    }

    /// The workspaces in Slack's sidebar order, or nil when the file is not
    /// the state Slack writes (unreadable JSON or no `workspaces`).
    public static func parse(_ data: Data) -> [SlackWorkspaceUnreads]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let workspaces = root["workspaces"] as? [String: Any] else { return nil }
        let teams = (root["webapp"] as? [String: Any])?["teams"] as? [String: Any] ?? [:]

        let list: [SlackWorkspaceUnreads] = workspaces.compactMap { key, value in
            guard let w = value as? [String: Any] else { return nil }
            let id = w["id"] as? String ?? key
            let counters = (teams[id] as? [String: Any])?["unreads"] as? [String: Any] ?? [:]
            let icon = w["icon"] as? [String: Any] ?? [:]
            let iconText = (icon["image_88"] ?? icon["image_68"]) as? String
            return SlackWorkspaceUnreads(
                id: id,
                name: w["name"] as? String ?? w["domain"] as? String ?? id,
                domain: w["domain"] as? String ?? "",
                iconURL: iconText.flatMap(URL.init(string:)),
                order: int(w["order"]) ?? Int.max,
                mentions: max(0, int(counters["unreadHighlights"]) ?? 0),
                unreads: max(0, int(counters["unreads"]) ?? 0)
            )
        }
        return list.sorted { ($0.order, $0.name) < ($1.order, $1.name) }
    }

    private static func int(_ value: Any?) -> Int? {
        switch value {
        case let n as Int: return n
        case let n as Double: return Int(n)
        case let n as NSNumber: return n.intValue
        default: return nil
        }
    }
}
