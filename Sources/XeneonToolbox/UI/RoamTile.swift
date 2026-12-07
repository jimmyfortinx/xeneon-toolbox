import SwiftUI
import AppKit
import ToolboxKit

/// Your Roam room at a glance: which room you are in, who is there with you,
/// and whether your mic is on (the header's mic, styled like Roam's toolbar:
/// tap it to mute or unmute). Below, your quick rooms (your office plus the
/// rooms pinned in Settings) show who is in each; tap one to join it.
struct RoamTile: View {
    @ObservedObject var service: RoamService
    var size: TileSize = .s

    private static let accent = Theme.gpu
    private static let personRow: CGFloat = 34
    private static let roomRow: CGFloat = 40
    private static let rowSpacing: CGFloat = 6
    private var wide: Bool { size.columns > 1 }
    private var tall: Bool { size.rows > 1 }

    var body: some View {
        TileSurface(accent: Self.accent) {
            VStack(alignment: .leading, spacing: 0) {
                TileHeader(title: "Roam", systemImage: "person.2.wave.2.fill", accent: Self.accent) {
                    if service.status == .ready, let p = service.presence { micButton(p) }
                }
                Spacer(minLength: 12).frame(maxHeight: 12)
                if service.status == .ready, let p = service.presence {
                    content(p)
                } else {
                    placeholder.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onAppear { service.start() }
        .onDisappear { service.stop() }
    }

    @ViewBuilder private func content(_ p: RoamPresence) -> some View {
        if wide {
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    roomHeading(p)
                    people(p).frame(maxHeight: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                quickRooms(p).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        } else if tall {
            VStack(alignment: .leading, spacing: 12) {
                roomHeading(p)
                people(p).frame(height: 4 * Self.personRow + 3 * 6, alignment: .topLeading)
                quickRooms(p).frame(maxHeight: .infinity, alignment: .topLeading)
            }
        } else {
            // Small: who is with you fits on one line under the room's name.
            VStack(alignment: .leading, spacing: 12) {
                roomHeading(p, companions: true)
                quickRooms(p).frame(maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
    }

    // MARK: Room

    private func roomHeading(_ p: RoamPresence, companions: Bool = false) -> some View {
        Button { service.openRoam() } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(Self.caption(p).uppercased())
                    .font(.deck(11, .semibold)).tracking(0.6).foregroundStyle(Theme.textFaint).lineLimit(1)
                Text(p.room?.name ?? "Not on this floor")
                    .font(.deck(wide ? 22 : 19, .semibold))
                    .foregroundStyle(p.room == nil ? Theme.textSecondary : Theme.textPrimary)
                    .lineLimit(1).minimumScaleFactor(0.75)
                if companions, p.room != nil {
                    Text(Self.companions(p)).font(.deck(12, .medium)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
    }

    static func caption(_ p: RoamPresence) -> String {
        [p.room?.kind, p.floor].compactMap { $0 }.joined(separator: " · ")
    }

    static func companions(_ p: RoamPresence) -> String {
        let total = p.others.count + p.unnamedOthers
        guard total > 0 else { return "Just you" }
        let first = p.others.prefix(2).map { $0.split(separator: " ").first.map(String.init) ?? $0 }
        let rest = total - first.count
        return "With " + first.joined(separator: ", ") + (rest > 0 ? " +\(rest)" : "")
    }

    // MARK: People

    @ViewBuilder private func people(_ p: RoamPresence) -> some View {
        if p.room == nil {
            Text("Open your room's floor in Roam to see who is with you.")
                .font(.deck(12, .medium)).foregroundStyle(Theme.textFaint)
                .fixedSize(horizontal: false, vertical: true)
        } else if p.others.isEmpty && p.unnamedOthers == 0 {
            HStack(spacing: 8) {
                Image(systemName: "person.fill").font(.system(size: 12)).foregroundStyle(Theme.textFaint)
                Text("Just you").font(.deck(14, .medium)).foregroundStyle(Theme.textSecondary)
            }
        } else {
            GeometryReader { geo in
                let fit = max(1, Int((geo.size.height + 6) / (Self.personRow + 6)))
                let total = p.others.count + p.unnamedOthers
                let shown = total > fit ? Array(p.others.prefix(fit - 1)) : p.others
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(shown, id: \.self) { person($0) }
                    if total > shown.count {
                        Text("+\(total - shown.count) more").font(.deck(13, .medium)).foregroundStyle(Theme.textFaint)
                            .frame(height: Self.personRow)
                    }
                }
            }
        }
    }

    private func person(_ name: String) -> some View {
        HStack(spacing: 10) {
            avatar(name, size: 30)
            Text(name).font(.deck(14, .medium)).foregroundStyle(Theme.textPrimary).lineLimit(1)
        }
        .frame(height: Self.personRow)
    }

    private func avatar(_ name: String, size: CGFloat) -> some View {
        Text(Self.initials(name)).font(.deck(size * 0.4, .semibold)).foregroundStyle(Self.accent)
            .frame(width: size, height: size)
            .background(Circle().fill(Color(hex: 0x231F2C)))
            .overlay(Circle().strokeBorder(Theme.tileTop, lineWidth: 1.5))
    }

    static func initials(_ name: String) -> String {
        let words = name.split(separator: " ").filter { $0.first?.isLetter == true }
        let letters = [words.first, words.count > 1 ? words.last : nil].compactMap { $0?.first }
        return String(letters).uppercased()
    }

    // MARK: Quick rooms

    @ViewBuilder private func quickRooms(_ p: RoamPresence) -> some View {
        // The room you are in is already the heading; list only where you can go.
        let rooms = service.quickRooms.filter { $0.key != p.room?.key }
        GeometryReader { geo in
            let fit = max(1, Int((geo.size.height + Self.rowSpacing) / (Self.roomRow + Self.rowSpacing)))
            VStack(alignment: .leading, spacing: Self.rowSpacing) {
                ForEach(rooms.prefix(fit)) { roomRow($0) }
                if service.pinnedKeys.isEmpty, fit > rooms.count, !size.isSmall {
                    Text("Pin the rooms you use in Settings → Roam.")
                        .font(.deck(11, .medium)).foregroundStyle(Theme.textFaint)
                        .frame(height: Self.roomRow, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: size.isSmall ? .bottomLeading : .topLeading)
        }
    }

    private func roomRow(_ q: RoamService.QuickRoom) -> some View {
        let people = q.room?.occupants ?? []
        return Button { service.join(q) } label: {
            HStack(spacing: 10) {
                Image(systemName: Self.symbol(forKind: q.kind)).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.white.opacity(0.06)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(q.key == service.presence?.officeKey ? "My office" : q.name)
                        .font(.deck(14, .semibold)).foregroundStyle(q.room == nil ? Theme.textFaint : Theme.textPrimary)
                        .lineLimit(1)
                    Text(Self.occupancy(q)).font(.deck(11, .medium)).foregroundStyle(Theme.textFaint).lineLimit(1)
                }
                Spacer(minLength: 4)
                if wide, !people.isEmpty { avatarStack(people) }
                if q.room != nil { joinLabel }
            }
            .padding(.leading, 7).padding(.trailing, 6)
            .frame(height: Self.roomRow)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.white.opacity(0.035)))
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.pressable)
        .disabled(q.room == nil)
    }

    private var joinLabel: some View {
        Text("Join").font(.deck(12, .semibold)).foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 11).frame(height: 28)
            .background(Capsule().fill(Color.white.opacity(0.09)))
    }

    private func avatarStack(_ names: [String]) -> some View {
        HStack(spacing: -7) {
            ForEach(names.prefix(3), id: \.self) { avatar($0, size: 24) }
        }
    }

    static func occupancy(_ q: RoamService.QuickRoom) -> String {
        guard let room = q.room else { return "Not on this floor" }
        switch room.label.occupantCount {
        case 0: return "Empty"
        case 1: return room.occupants.first ?? "1 person"
        case let n: return "\(n) people"
        }
    }

    static func symbol(forKind kind: String) -> String {
        switch kind {
        case "Private Office": return "door.left.hand.closed"
        case "Video Room": return "video.fill"
        case "Audio Room": return "headphones"
        case "Theater", "Auditorium": return "theatermasks.fill"
        default: return "person.2.fill"
        }
    }

    // MARK: Mic

    /// Styled like Roam's toolbar: a plain mic when you can be heard, a red
    /// slashed mic when muted, no coloured fill.
    private func micButton(_ p: RoamPresence) -> some View {
        let look = Self.micLook(p.mic)
        return Button { service.toggleMic() } label: {
            HStack(spacing: 7) {
                Image(systemName: look.symbol).font(.system(size: 15, weight: .medium)).foregroundStyle(look.color)
                if !size.isSmall {
                    Text(look.text).font(.deck(12, .semibold)).foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(minWidth: 44, minHeight: 32)
            .background(Capsule().fill(Color.white.opacity(0.06)))
            .contentShape(Capsule())
        }
        .buttonStyle(.pressable)
        .disabled(!p.canToggleMic)
    }

    static func micLook(_ mic: RoamMicState?) -> (symbol: String, text: String, color: Color) {
        switch mic {
        case .live: return ("mic", "Mic on", Theme.textPrimary)
        case .muted: return ("mic.slash", "Muted", Theme.critical)
        case .switching: return ("arrow.triangle.2.circlepath", "Switching", Theme.textSecondary)
        case .noAudio, nil: return ("speaker.slash", "No audio", Theme.textFaint)
        }
    }

    // MARK: Placeholder

    @ViewBuilder private var placeholder: some View {
        VStack(spacing: 10) {
            Image(systemName: placeholderSymbol).font(.system(size: 28)).foregroundStyle(Theme.textFaint)
            Text(placeholderText).font(.deck(14, .semibold)).foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if service.status == .needsAccessibility {
                Button { service.openAccessibilitySettings() } label: {
                    Label("Open Accessibility", systemImage: "arrow.up.forward.app")
                        .font(.deck(13, .semibold)).foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 14).frame(height: 40)
                        .background(Capsule().fill(Self.accent.opacity(0.18)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.pressable)
            }
        }
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            if [.notRunning, .noWindow].contains(service.status) { service.openRoam() }
        }
    }

    private var placeholderSymbol: String {
        switch service.status {
        case .needsAccessibility: return "lock"
        case .noWindow: return "macwindow"
        default: return "person.2.wave.2"
        }
    }

    private var placeholderText: String {
        switch service.status {
        case .loading, .ready: return "Reading Roam…"
        case .notInstalled: return "Install Roam to see your room"
        case .notRunning: return "Roam is closed. Tap to open it."
        case .needsAccessibility: return "Allow Accessibility so the tile can read Roam's window"
        case .noWindow: return "Open Roam's window to see your room"
        }
    }
}

private extension TileSize {
    var isSmall: Bool { self == .s }
}

/// Settings → Roam: tap the floor's shared rooms to pin them as quick rooms.
/// The list comes from Roam's window, so it shows the floor Roam has open.
struct RoamQuickRoomSettings: View {
    @ObservedObject var service: RoamService

    var body: some View {
        let shared = service.floorRooms.filter { !$0.label.isPrivateOffice }
        VStack(alignment: .leading, spacing: 10) {
            if shared.isEmpty {
                Text("Open Roam on your floor to list its rooms here.")
                    .font(.deck(13)).foregroundStyle(Theme.textFaint)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(shared) { chip($0) }
                }
            }
            let missing = service.pinnedKeys.filter { key in !shared.contains { $0.id == key } }
            if !missing.isEmpty {
                Text("Also pinned, on another floor: " + missing.joined(separator: ", "))
                    .font(.deck(12)).foregroundStyle(Theme.textFaint)
                Button { missing.forEach(service.togglePin) } label: {
                    Text("Unpin those").font(.deck(13, .semibold)).foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 12).frame(height: 36)
                        .background(Capsule().fill(Color.white.opacity(0.06)))
                        .contentShape(Capsule())
                }.buttonStyle(.pressable)
            }
        }
        .onAppear { service.refreshNow() }
    }

    private func chip(_ room: RoamFloorRoom) -> some View {
        let on = service.isPinned(room.id)
        return Button { service.togglePin(room.id) } label: {
            HStack(spacing: 8) {
                Image(systemName: on ? "pin.fill" : RoamTile.symbol(forKind: room.label.kind))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(on ? Theme.gpu : Theme.textFaint)
                Text(room.label.name).font(.deck(14, .semibold)).lineLimit(1)
                    .foregroundStyle(on ? Theme.textPrimary : Theme.textSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).frame(height: 40)
            .background(Capsule().fill(on ? Theme.gpu.opacity(0.16) : Color.white.opacity(0.05)))
            .overlay(Capsule().strokeBorder(on ? Theme.gpu.opacity(0.4) : .clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.pressable)
    }
}
