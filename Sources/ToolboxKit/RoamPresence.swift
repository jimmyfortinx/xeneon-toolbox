import Foundation

// Roam (ro.am) has no local API, but its window is an accessible web page:
// every room on the floor map is a button labelled "<Room type>. <Name>.
// <N> occupants" (or "Empty"), each occupant's seat carries their name as
// help text, and the toolbar's mic button is titled "Mute" while you can be
// heard. The app reads those labels through the Accessibility API; this file
// turns them into who is where. The labels are Roam's internal UI, so
// anything unknown decodes to nil instead of failing.

/// One room on the floor map, as its accessibility labels describe it.
public struct RoamRoomLabel: Equatable, Sendable {
    public var kind: String         // "Private Office", "Audio Room", "Video Room"…
    public var name: String         // the room's name, or the office owner's
    public var occupantCount: Int

    public init(kind: String, name: String, occupantCount: Int) {
        self.kind = kind
        self.name = name
        self.occupantCount = occupantCount
    }

    /// "Video Room. DSM": stays the same when people come and go, so it
    /// identifies a room across reads (and starts its button's title).
    public var key: String { "\(kind). \(name)" }

    /// Private offices belong to a person; the other rooms are shared.
    public var isPrivateOffice: Bool { kind == "Private Office" }

    /// Parses "Private Office. Jimmy Fortin. 1 occupants" or
    /// "Audio Room. Platform. Empty". The name may itself contain ". ".
    public static func parse(_ label: String) -> RoamRoomLabel? {
        let parts = label.components(separatedBy: ". ")
        guard parts.count >= 3, let last = parts.last else { return nil }
        let count: Int
        if last == "Empty" {
            count = 0
        } else if last.hasSuffix(" occupants") || last.hasSuffix(" occupant"),
                  let n = Int(last.split(separator: " ").first ?? "") {
            count = n
        } else {
            return nil
        }
        let kind = parts[0].trimmingCharacters(in: .whitespaces)
        let name = parts[1..<(parts.count - 1)].joined(separator: ". ").trimmingCharacters(in: .whitespaces)
        guard !kind.isEmpty, !name.isEmpty else { return nil }
        return RoamRoomLabel(kind: kind, name: name, occupantCount: count)
    }
}

/// What the toolbar's mic button says about your microphone.
public enum RoamMicState: Equatable, Sendable {
    case live           // others can hear you
    case muted          // muted, or push-to-talk and not holding the key
    case noAudio        // not connected to audio (no conversation)
    case switching      // Roam is changing rooms

    /// Maps the mic button's title. Roam's labels: "Mute" / "Unmute",
    /// "Talking…" / "Hold to Talk" (push-to-talk), "Whispering…" /
    /// "Hold to Whisper", "Reception Too Crowded", "Audio" / "No Audio",
    /// "Switching".
    public static func parse(_ title: String) -> RoamMicState? {
        switch title {
        case "Mute", "Talking…", "Talking...", "Whispering…", "Whispering...": return .live
        case "Unmute", "Hold to Talk", "Hold to Whisper", "Reception Too Crowded": return .muted
        case "Audio", "No Audio": return .noAudio
        case "Switching": return .switching
        default: return nil
        }
    }

    /// A plain press toggles the mic only for "Mute" / "Unmute"; the
    /// push-to-talk labels need a held key instead.
    public static func canToggle(_ title: String) -> Bool { title == "Mute" || title == "Unmute" }
}

/// The raw labels read from Roam's window, before interpretation.
public struct RoamWindowSnapshot: Equatable, Sendable {
    public struct Room: Equatable, Sendable {
        public var label: String
        /// Names from the occupants' avatars, in map order (may repeat).
        public var occupants: [String]
        public init(label: String, occupants: [String]) {
            self.label = label
            self.occupants = occupants
        }
    }

    public var windowTitle: String
    /// "Jimmy Fortin’s Lobby": the signed-in user's personal lobby.
    public var lobbyTitle: String?
    public var rooms: [Room]
    public var micTitle: String?

    public init(windowTitle: String, lobbyTitle: String?, rooms: [Room], micTitle: String?) {
        self.windowTitle = windowTitle
        self.lobbyTitle = lobbyTitle
        self.rooms = rooms
        self.micTitle = micTitle
    }
}

/// A room on the floor shown, with the people in it.
public struct RoamFloorRoom: Equatable, Identifiable, Sendable {
    public var label: RoamRoomLabel
    /// Occupant names, without repeats, in map order.
    public var occupants: [String]
    public var id: String { label.key }

    public init(label: RoamRoomLabel, occupants: [String]) {
        self.label = label
        self.occupants = occupants
    }

    /// Every room of the snapshot whose label parses, first one per key.
    public static func all(from snapshot: RoamWindowSnapshot) -> [RoamFloorRoom] {
        var seen = Set<String>()
        return snapshot.rooms.compactMap { room in
            guard let label = RoamRoomLabel.parse(room.label), seen.insert(label.key).inserted else { return nil }
            var names: [String] = []
            for name in room.occupants where label.occupantCount > 0 && !names.contains(name) { names.append(name) }
            return RoamFloorRoom(label: label, occupants: names)
        }
    }
}

/// Where you are in Roam, who is with you, and whether you can be heard.
public struct RoamPresence: Equatable, Sendable {
    /// The signed-in user's name, as Roam shows it.
    public var userName: String?
    /// The floor shown in the window ("Migration"), from its title.
    public var floor: String?
    /// The room you are in, when it is on the floor shown.
    public var room: RoamRoomLabel?
    /// Everyone else in your room, in map order.
    public var others: [String]
    public var mic: RoamMicState?
    public var canToggleMic: Bool

    /// People in the room that the map does not name (a full room shows "+N").
    public var unnamedOthers: Int {
        guard let room else { return 0 }
        return max(0, room.occupantCount - 1 - others.count)
    }

    public init(userName: String? = nil, floor: String?, room: RoamRoomLabel?, others: [String],
                mic: RoamMicState?, canToggleMic: Bool) {
        self.userName = userName
        self.floor = floor
        self.room = room
        self.others = others
        self.mic = mic
        self.canToggleMic = canToggleMic
    }

    /// "Migration — gaiia - Roam" → "Migration". Nil for a bare "Roam".
    public static func floor(fromWindowTitle title: String) -> String? {
        var t = title
        for suffix in [" - Roam", " — Roam"] where t.hasSuffix(suffix) { t = String(t.dropLast(suffix.count)) }
        if let dash = t.range(of: " — ") { t = String(t[..<dash.lowerBound]) }
        t = t.trimmingCharacters(in: .whitespaces)
        return t.isEmpty || t == "Roam" ? nil : t
    }

    /// "Jimmy Fortin’s Lobby" → "Jimmy Fortin".
    public static func userName(fromLobbyTitle title: String) -> String? {
        for suffix in ["’s Lobby", "'s Lobby"] where title.hasSuffix(suffix) {
            let name = title.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : name
        }
        return nil
    }

    /// Finds the room whose seats hold `userName`. The lobby title names the
    /// signed-in user; `fallbackName` (the Mac account's full name) covers a
    /// window where the lobby is not shown.
    public static func make(from snapshot: RoamWindowSnapshot, fallbackName: String?) -> RoamPresence {
        let me = snapshot.lobbyTitle.flatMap(userName(fromLobbyTitle:)) ?? fallbackName
        // A room whose label says "Empty" holds no one, whatever names its seats carry.
        let mine = me.flatMap { name in
            snapshot.rooms.first { room in
                (RoamRoomLabel.parse(room.label)?.occupantCount ?? 0) > 0 && room.occupants.contains { same($0, name) }
            }
        }
        let room = mine.flatMap { RoamRoomLabel.parse($0.label) }
        var others: [String] = []
        for name in mine?.occupants ?? [] where !(me.map { same(name, $0) } ?? false) {
            if !others.contains(where: { same($0, name) }) { others.append(name) }
        }
        return RoamPresence(
            userName: me,
            floor: floor(fromWindowTitle: snapshot.windowTitle),
            room: room,
            others: others,
            mic: snapshot.micTitle.flatMap(RoamMicState.parse),
            canToggleMic: snapshot.micTitle.map(RoamMicState.canToggle) ?? false
        )
    }

    /// The key of the user's own private office ("Private Office. Jimmy Fortin").
    public var officeKey: String? { userName.map { "Private Office. \($0)" } }

    static func same(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
}
