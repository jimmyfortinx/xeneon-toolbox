import AppKit
import ApplicationServices
import ToolboxKit

/// Feeds the Roam tile by reading Roam's window through the Accessibility API
/// (the same permission that moves windows onto the Edge). Roam is an Electron
/// app, so it is first asked to expose its page (`AXManualAccessibility`);
/// then the floor map's labels say which room you are in and who sits where,
/// and the toolbar's mic button says whether you are muted. One read walks
/// about 850 elements in ~50 ms, off the main thread. Roam's accessibility
/// notifications (a room label's count or the mic button's title changing,
/// a video room's window opening) trigger a read within ~150 ms, so muting
/// or changing rooms shows at once; a slow poll covers anything they miss. Muting and joining
/// press Roam's own buttons, so Roam stays the one source of truth.
@MainActor
final class RoamService: ObservableObject {
    enum Status: Equatable {
        case loading
        case ready
        case notInstalled
        case notRunning
        case needsAccessibility
        case noWindow           // Roam runs with its window closed
    }

    /// A room the tile keeps one tap away: the user's office, then the rooms
    /// picked in Settings. `room` is nil when it is not on the floor shown.
    struct QuickRoom: Identifiable, Equatable {
        var key: String
        var room: RoamFloorRoom?
        var id: String { key }
        var name: String { room?.label.name ?? String(key.split(separator: ".", maxSplits: 1).last ?? "").trimmingCharacters(in: .whitespaces) }
        var kind: String { room?.label.kind ?? String(key.split(separator: ".").first ?? "") }
    }

    nonisolated static let bundleID = "inc.wonder.roam"
    /// Fallback poll; notifications do the fast path.
    private static let refreshInterval: TimeInterval = 10
    /// Coalesces a burst of notifications into one read.
    private static let eventDelay: TimeInterval = 0.15
    private static let quickRoomsKey = "dashboard.roam.quickRooms"

    @Published private(set) var status: Status = .loading
    @Published private(set) var presence: RoamPresence?
    /// Every room of the floor shown, in map order.
    @Published private(set) var floorRooms: [RoamFloorRoom] = []
    /// Room keys ("Video Room. DSM") picked in Settings, in the order picked.
    @Published private(set) var pinnedKeys: [String] = AppDefaults.shared.stringArray(forKey: RoamService.quickRoomsKey) ?? []

    private var timer: Timer?
    private let reader = RoamWindowReader()
    private var readInFlight = false
    /// A notification arrived during a read: read again when it ends.
    private var readAgain = false
    private var eventRefresh: DispatchWorkItem?
    private var observer: RoamEventObserver?
    private var users = TileUsers()

    var quickRooms: [QuickRoom] {
        var keys: [String] = []
        if let office = presence?.officeKey { keys.append(office) }
        for key in pinnedKeys where !keys.contains(key) { keys.append(key) }
        return keys.map { key in QuickRoom(key: key, room: floorRooms.first { $0.id == key }) }
    }

    /// Each Roam tile calls it when it appears, and `stop()` when it goes
    /// away: the service runs while at least one tile shows it.
    func start() {
        guard users.add(), timer == nil else { return }
        // XENEON_ROAM_DEMO renders a shared room without Roam, for screenshots.
        if ProcessInfo.processInfo.environment["XENEON_ROAM_DEMO"] != nil {
            showDemo()
            return
        }
        refresh()
        let t = Timer(timeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        guard users.remove() else { return }
        timer?.invalidate()
        timer = nil
        observer = nil
        eventRefresh?.cancel()
        eventRefresh = nil
    }

    /// Called for each accessibility notification from Roam.
    private func roamChanged() {
        guard timer != nil, eventRefresh == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.eventRefresh = nil
                self?.refresh()
            }
        }
        eventRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.eventDelay, execute: work)
    }

    /// (Re)attaches the observer when Roam starts or restarts.
    private func observe(_ pid: pid_t) {
        guard timer != nil, observer?.pid != pid else { return }
        observer = RoamEventObserver(pid: pid) { [weak self] in
            MainActor.assumeIsolated { self?.roamChanged() }
        }
    }

    /// One read, for Settings to list the floor's rooms while the tile is away.
    func refreshNow() {
        if ProcessInfo.processInfo.environment["XENEON_ROAM_DEMO"] != nil { showDemo() } else { refresh() }
    }

    func isPinned(_ key: String) -> Bool { pinnedKeys.contains(key) }

    func togglePin(_ key: String) {
        if let i = pinnedKeys.firstIndex(of: key) { pinnedKeys.remove(at: i) } else { pinnedKeys.append(key) }
        AppDefaults.shared.set(pinnedKeys, forKey: Self.quickRoomsKey)
    }

    func openRoam() {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first {
            app.activate()
            return
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    func openAccessibilitySettings() {
        NSWorkspace.shared.open(AppPermission.accessibility.settingsURL)
    }

    func toggleMic() {
        guard presence?.canToggleMic == true else { return }
        reader.pressMic { [weak self] in self?.refreshSoon() }
    }

    /// Clicks the room on Roam's map, which moves you in (or knocks when it is locked).
    func join(_ quick: QuickRoom) {
        guard quick.room != nil, presence?.room?.key != quick.key else { return }
        reader.pressRoom(key: quick.key) { [weak self] in self?.refreshSoon() }
    }

    private nonisolated func refreshSoon() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            self?.refresh()
        }
    }

    private func refresh() {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first else {
            let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) != nil
            set(installed ? .notRunning : .notInstalled, nil, [])
            return
        }
        guard AXIsProcessTrusted() else {
            set(.needsAccessibility, nil, [])
            return
        }
        guard !readInFlight else {
            readAgain = true
            return
        }
        readInFlight = true
        let fallbackName = NSFullUserName()
        reader.read(pid: app.processIdentifier) { [weak self] snapshot in
            Task { @MainActor in
                guard let self else { return }
                self.readInFlight = false
                // The first read turns on Roam's accessibility tree; observe after it.
                self.observe(app.processIdentifier)
                if self.readAgain {
                    self.readAgain = false
                    self.roamChanged()
                }
                guard let snapshot else {
                    self.set(.noWindow, nil, [])
                    return
                }
                self.set(.ready, RoamPresence.make(from: snapshot, fallbackName: fallbackName),
                         RoamFloorRoom.all(from: snapshot))
            }
        }
    }

    private func showDemo() {
        let office = RoamRoomLabel(kind: "Private Office", name: "Ada Lovelace", occupantCount: 0)
        let sync = RoamRoomLabel(kind: "Video Room", name: "Daily sync", occupantCount: 4)
        let team = RoamRoomLabel(kind: "Audio Room", name: "Engine", occupantCount: 3)
        if pinnedKeys.isEmpty { pinnedKeys = [sync.key, team.key] }
        set(.ready, RoamPresence(userName: "Ada Lovelace", floor: "Design", room: team,
                                 others: ["Grace Hopper", "Alan Turing"], mic: .muted, canToggleMic: true),
            [RoamFloorRoom(label: office, occupants: []),
             RoamFloorRoom(label: sync, occupants: ["Edsger Dijkstra", "Barbara Liskov", "Donald Knuth", "Ken Thompson"]),
             RoamFloorRoom(label: team, occupants: ["Ada Lovelace", "Grace Hopper", "Alan Turing"])])
    }

    private func set(_ status: Status, _ presence: RoamPresence?, _ rooms: [RoamFloorRoom]) {
        if self.status != status { self.status = status }
        if self.presence != presence { self.presence = presence }
        if floorRooms != rooms { floorRooms = rooms }
    }
}

/// Listens to Roam's accessibility notifications on the main run loop and
/// calls `onChange` for each one. Stops listening when released.
private final class RoamEventObserver {
    let pid: pid_t
    private var observer: AXObserver?
    private let app: AXUIElement
    private let box: Box

    private final class Box {
        let onChange: () -> Void
        init(_ onChange: @escaping () -> Void) { self.onChange = onChange }
    }

    /// Measured on Roam 241: a room label's count and the mic button's
    /// title both change through AXTitleChanged; a video room's window comes
    /// and goes with the window notifications. AXCreated/AXUIElementDestroyed
    /// are left out: Roam recreates a hidden window every 18 s.
    private static let notifications = [
        "AXTitleChanged", "AXWindowCreated", "AXFocusedWindowChanged",
    ]

    init?(pid: pid_t, onChange: @escaping () -> Void) {
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        box = Box(onChange)
        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            Unmanaged<Box>.fromOpaque(refcon).takeUnretainedValue().onChange()
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created else { return nil }
        AXUIElementSetMessagingTimeout(app, 1.0)
        let refcon = Unmanaged.passUnretained(box).toOpaque()
        for name in Self.notifications {
            AXObserverAddNotification(created, app, name as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        observer = created
    }

    deinit {
        guard let observer else { return }
        for name in Self.notifications { AXObserverRemoveNotification(observer, app, name as CFString) }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
}

/// Walks Roam's accessibility tree on its own queue. AX calls block until the
/// other app answers, so they never run on the main thread.
private final class RoamWindowReader: @unchecked Sendable {
    private let queue = DispatchQueue(label: "xeneon.roam.ax", qos: .utility)
    // Touched only on `queue`.
    private var enabledPid: pid_t?
    private var micButton: AXUIElement?
    private var roomButtons: [String: AXUIElement] = [:]

    private static let attributes = [
        kAXRoleAttribute, kAXTitleAttribute, kAXValueAttribute, kAXHelpAttribute, kAXChildrenAttribute,
    ] as CFArray
    private static let maxElements = 6000
    private static let maxDepth = 80

    /// Calls back with nil when Roam shows no window.
    func read(pid: pid_t, completion: @escaping @Sendable (RoamWindowSnapshot?) -> Void) {
        queue.async { [self] in
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 1.0)
            if enabledPid != pid {
                // Chromium builds its accessibility tree only when asked.
                AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                enabledPid = pid
            }
            let windows = Self.windows(of: app)
            guard let window = windows.first else {
                micButton = nil
                roomButtons = [:]
                completion(nil)
                return
            }
            // The floor map lives in the main window. A video room opens its
            // own window ("DSM — Roam"); its toolbar may hold the mic instead.
            var walk = Walk()
            for (index, w) in windows.enumerated() where index == 0 || walk.micTitle == nil {
                walk.visit(w, depth: 0, inToolbar: false, room: nil)
            }
            micButton = walk.micButton
            roomButtons = walk.roomButtons
            completion(RoamWindowSnapshot(
                windowTitle: Self.string(window, kAXTitleAttribute) ?? "",
                lobbyTitle: walk.lobby,
                rooms: walk.rooms,
                micTitle: walk.micTitle
            ))
        }
    }

    func pressMic(completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            if let micButton { AXUIElementPerformAction(micButton, kAXPressAction as CFString) }
            completion()
        }
    }

    func pressRoom(key: String, completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            if let button = roomButtons[key] { AXUIElementPerformAction(button, kAXPressAction as CFString) }
            completion()
        }
    }

    /// Roam's windows, main window first. The main window is titled
    /// "<Floor> — <Org> - Roam" (or just "Roam" while it loads); a video
    /// room's window is "<Room> — Roam", with an em dash.
    private static func windows(of app: AXUIElement) -> [AXUIElement] {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement], !windows.isEmpty else { return [] }
        let titles = windows.map { string($0, kAXTitleAttribute) ?? "" }
        let main = titles.firstIndex { $0.hasSuffix(" - Roam") } ?? titles.firstIndex { $0 == "Roam" } ?? 0
        return [windows[main]] + windows.enumerated().filter { $0.offset != main }.map(\.element)
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    /// One pass over the tree. On the floor map a room's button and its seats
    /// are siblings: the button carries the room's label, the seats that
    /// follow it hold their occupant's avatar, an image named after them.
    private struct Walk {
        var rooms: [RoamWindowSnapshot.Room] = []
        var lobby: String?
        var micTitle: String?
        var micButton: AXUIElement?
        var roomButtons: [String: AXUIElement] = [:]
        var count = 0

        /// Returns the room label when `element` is a room's button, so the
        /// caller can give it the seats that follow.
        @discardableResult
        mutating func visit(_ element: AXUIElement, depth: Int, inToolbar: Bool, room: Int?) -> String? {
            count += 1
            guard count < RoamWindowReader.maxElements, depth < RoamWindowReader.maxDepth else { return nil }
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, RoamWindowReader.attributes, [], &raw) == .success,
                  let values = raw as? [AnyObject], values.count == 5 else { return nil }
            let role = values[0] as? String ?? ""
            let title = values[1] as? String ?? ""

            if role == kAXButtonRole, !inToolbar, RoamRoomLabel.parse(title) != nil { return title }
            // An occupant is an avatar image named after them. Seats carry a
            // name too (a private office's seat keeps its owner's name while
            // empty), so only images count.
            if let room, role == kAXImageRole {
                let name = (values[3] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? title
                if !name.isEmpty { rooms[room].occupants.append(name) }
            }
            if role == kAXStaticTextRole, lobby == nil, let text = values[2] as? String,
               RoamPresence.userName(fromLobbyTitle: text) != nil {
                lobby = text
            }
            if inToolbar, micTitle == nil, role == kAXButtonRole, RoamMicState.parse(title) != nil {
                micTitle = title
                micButton = element
            }

            let toolbar = inToolbar || role == kAXToolbarRole
            var current = room
            for child in values[4] as? [AXUIElement] ?? [] {
                if let label = visit(child, depth: depth + 1, inToolbar: toolbar, room: current) {
                    if let key = RoamRoomLabel.parse(label)?.key, roomButtons[key] == nil { roomButtons[key] = child }
                    rooms.append(.init(label: label, occupants: []))
                    current = rooms.count - 1
                }
            }
            return nil
        }
    }
}
