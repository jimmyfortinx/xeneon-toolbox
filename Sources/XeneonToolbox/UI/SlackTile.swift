import SwiftUI
import AppKit
import ToolboxKit

/// The Slack messages you missed, read through the Slack desktop app's
/// session: mentions of you or your groups first, then newest first, each with
/// a two-line preview. The count is the one on Slack's red badge. Tap a
/// message to open it in Slack. Without the app's session (keychain refused,
/// signed out), it falls back to the unread counters per workspace.
struct SlackTile: View {
    @ObservedObject var service: SlackUnreadsService
    var size: TileSize = .s

    private static let accent = Theme.memory
    private static let rowHeight: CGFloat = 48
    private static let cardHeight: CGFloat = 84
    private static let cardSpacing: CGFloat = 6
    private var wide: Bool { size.columns > 1 }
    private var showsMessages: Bool { service.previews == .ready }

    var body: some View {
        TileSurface(accent: Self.accent) {
            VStack(alignment: .leading, spacing: 0) {
                TileHeader(title: "Slack", systemImage: "number", accent: Self.accent) {
                    headerCount
                }
                Spacer(minLength: 14).frame(maxHeight: 14)
                if showsMessages {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        GeometryReader { geo in
                            messageList(fitting: geo.size.height, now: context.date)
                        }
                    }
                    // Only Slack has a real-time feed; say so when it drops instead of
                    // keeping a status dot in the header that the other tiles lack.
                    if !service.live {
                        footnote("Reconnecting to Slack…").padding(.top, 6)
                    }
                } else {
                    if service.status == .ready, !service.workspaces.isEmpty {
                        rows
                    } else if service.status == .blocked {
                        accessHelp.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        placeholder.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Spacer(minLength: 0)
                    if service.previews == .keychainDenied, service.status == .ready {
                        keychainHelp
                    } else if service.status == .ready, !service.workspaces.isEmpty, !service.slackRunning {
                        footnote("Slack is closed. Counts may be old.")
                    }
                }
            }
        }
        .onAppear { service.start() }
        .onDisappear { service.stop() }
    }

    @ViewBuilder private var headerCount: some View {
        let count = showsMessages ? service.unreadTotal : service.totalMentions
        if count > 0 || showsMessages {
            Text("\(count)").font(.readout(13, .medium)).foregroundStyle(Theme.textFaint)
        }
    }

    // MARK: - Missed messages

    @ViewBuilder private func messageList(fitting height: CGFloat, now: Date) -> some View {
        let list = service.messages
        let hidden = service.unreadTotal - list.count
        let noteHeight: CGFloat = 20
        let perColumn = max(1, Int((height - noteHeight + Self.cardSpacing) / (Self.cardHeight + Self.cardSpacing)))
        let shown = Array(list.prefix(perColumn * (wide ? 2 : 1)))
        let more = hidden + list.count - shown.count
        VStack(alignment: .leading, spacing: Self.cardSpacing) {
            if list.isEmpty {
                caughtUp.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if wide {
                HStack(alignment: .top, spacing: 10) {
                    cardColumn(Array(shown.prefix(perColumn)), now: now)
                    cardColumn(Array(shown.dropFirst(perColumn)), now: now)
                }
                Spacer(minLength: 0)
            } else {
                cardColumn(shown, now: now)
                Spacer(minLength: 0)
            }
            if more > 0 {
                Button { service.openSlack() } label: {
                    Text("\(more) more in Slack").font(.deck(12)).foregroundStyle(Theme.textFaint)
                        .frame(height: noteHeight).contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
            }
        }
    }

    private func cardColumn(_ items: [SlackMissedMessage], now: Date) -> some View {
        VStack(spacing: Self.cardSpacing) {
            ForEach(items) { card($0, now: now) }
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private func card(_ m: SlackMissedMessage, now: Date) -> some View {
        Button { service.open(m) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    avatar(m)
                    Text(m.author).font(.deck(13, .semibold)).foregroundStyle(Theme.textPrimary)
                        .lineLimit(1).layoutPriority(1)
                    HStack(spacing: 3) {
                        if m.isPriority {
                            Image(systemName: "at").font(.system(size: 10, weight: .bold))
                        }
                        Text(m.place).lineLimit(1)
                    }
                    .font(.deck(11)).foregroundStyle(m.isPriority ? Self.accent : Theme.textFaint)
                    Spacer(minLength: 4)
                    if m.unreadCount > 1 {
                        Text("\(m.unreadCount)").font(.readout(11, .semibold)).foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 6).frame(minWidth: 20, minHeight: 18)
                            .background(Capsule().fill(Color.white.opacity(0.08)))
                    }
                    Text(T3ThreadsTile.age(m.date, now: now)).font(.deck(11)).foregroundStyle(Theme.textFaint)
                }
                Text(m.text).font(.deck(13, .regular)).foregroundStyle(Theme.textSecondary)
                    .lineLimit(2).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(height: Self.cardHeight, alignment: .top)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.05)))
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.pressable)
    }

    private func avatar(_ m: SlackMissedMessage) -> some View {
        AsyncImage(url: m.avatarURL) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Text(String(m.author.prefix(1)).uppercased()).font(.deck(11, .semibold)).foregroundStyle(Self.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Self.accent.opacity(0.14))
            }
        }
        .frame(width: 24, height: 24)
        .clipShape(Circle())
        .overlay(alignment: .bottomTrailing) {
            if service.multipleTeams { teamBadge(m) }
        }
    }

    /// The workspace, when more than one is signed in.
    private func teamBadge(_ m: SlackMissedMessage) -> some View {
        AsyncImage(url: m.teamIconURL) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Text(String(m.teamName.prefix(1)).uppercased()).font(.deck(7, .bold)).foregroundStyle(Theme.textPrimary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.tileTop)
            }
        }
        .frame(width: 12, height: 12)
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(Theme.tileBottom, lineWidth: 1.5))
        .offset(x: 4, y: 4)
    }

    private var caughtUp: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark").font(.system(size: 28, weight: .semibold)).foregroundStyle(Color(hex: 0x6EE7B7))
            Text("All caught up").font(.deck(14)).foregroundStyle(Theme.textSecondary)
        }
        .contentShape(Rectangle())
        .onTapGesture { service.openSlack() }
    }

    /// The keychain prompt was refused: the tile shows counters only.
    private var keychainHelp: some View {
        Button { service.allowKeychainAccess() } label: {
            HStack(spacing: 6) {
                Image(systemName: "key.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.warning)
                Text("Show messages: allow keychain access").font(.deck(12)).foregroundStyle(Theme.textFaint).lineLimit(1)
            }
            .frame(height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
    }

    // MARK: - Fallback: counters per workspace

    @ViewBuilder private var rows: some View {
        let list = service.workspaces
        // Wide: split evenly so two workspaces sit side by side.
        let perColumn = size.columns > 1 ? min(3, (list.count + 1) / 2) : 3
        if size.columns > 1 {
            HStack(alignment: .top, spacing: 10) {
                column(Array(list.prefix(perColumn)))
                column(Array(list.dropFirst(perColumn).prefix(perColumn)))
            }
        } else {
            column(Array(list.prefix(perColumn)))
        }
    }

    private func column(_ items: [SlackWorkspaceUnreads]) -> some View {
        VStack(spacing: 6) {
            ForEach(items) { row($0) }
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private func row(_ w: SlackWorkspaceUnreads) -> some View {
        Button { service.open(w) } label: {
            HStack(spacing: 10) {
                icon(w)
                VStack(alignment: .leading, spacing: 1) {
                    Text(w.name).font(.deck(14, w.hasActivity ? .semibold : .medium))
                        .foregroundStyle(w.hasActivity ? Theme.textPrimary : Theme.textSecondary).lineLimit(1)
                    Text(Self.detail(w)).font(.deck(11, .medium)).foregroundStyle(Theme.textFaint).lineLimit(1)
                }
                Spacer(minLength: 6)
                badge(w)
            }
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .opacity(service.slackRunning ? 1 : 0.6)
    }

    private func icon(_ w: SlackWorkspaceUnreads) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.badgeCorner, style: .continuous)
        return AsyncImage(url: w.iconURL) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Text(String(w.name.prefix(1)).uppercased()).font(.deck(14, .semibold)).foregroundStyle(Self.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Self.accent.opacity(0.14))
            }
        }
        .frame(width: 30, height: 30)
        .clipShape(shape)
    }

    @ViewBuilder private func badge(_ w: SlackWorkspaceUnreads) -> some View {
        if w.mentions > 0 {
            Text(w.mentions > 99 ? "99+" : "\(w.mentions)").font(.readout(13, .semibold)).foregroundStyle(.white)
                .padding(.horizontal, 7).frame(minWidth: 24, minHeight: 22)
                .background(Capsule().fill(Theme.critical))
        } else if w.unreads > 0 {
            Circle().fill(Theme.textPrimary).frame(width: 8, height: 8)
        }
    }

    static func detail(_ w: SlackWorkspaceUnreads) -> String {
        switch (w.mentions, w.unreads) {
        case (0, 0): return "All caught up"
        case (0, _): return "New messages"
        case (1, _): return "1 mention or DM"
        case (let n, _): return "\(n) mentions or DMs"
        }
    }

    @ViewBuilder private var placeholder: some View {
        VStack(spacing: 8) {
            Image(systemName: placeholderSymbol).font(.system(size: 28)).foregroundStyle(Theme.textFaint)
            Text(placeholderText).font(.deck(14, .semibold)).foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .onTapGesture { if service.status == .ready || service.status == .notInstalled { service.openSlack() } }
    }

    /// macOS protects other apps' data. Full Disk Access is the one switch
    /// that covers it, and the tile recovers on its own once it is on.
    private var accessHelp: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.shield").font(.system(size: 26)).foregroundStyle(Theme.textFaint)
            Text("macOS blocks access to Slack's data").font(.deck(14, .semibold)).foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Button { service.openFullDiskAccessSettings() } label: {
                Label("Open Full Disk Access", systemImage: "arrow.up.forward.app")
                    .font(.deck(13, .semibold)).foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 14).frame(height: 40)
                    .background(Capsule().fill(Self.accent.opacity(0.18)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
            Text("Turn on Xeneon Toolbox in the list. This tile updates by itself.")
                .font(.deck(11, .medium)).foregroundStyle(Theme.textFaint)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
    }

    private var placeholderSymbol: String {
        switch service.status {
        case .blocked: return "lock"
        case .unreadable: return "exclamationmark.triangle"
        default: return "number"
        }
    }

    private var placeholderText: String {
        switch service.status {
        case .loading: return "Reading Slack…"
        case .ready: return "Sign in to Slack to see your workspaces"
        case .notInstalled: return "Install and open the Slack app"
        case .blocked: return "macOS blocks access to Slack's data"
        case .unreadable: return "Slack changed its data format. Update Xeneon Toolbox."
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text).font(.deck(11, .medium)).foregroundStyle(Theme.textFaint).lineLimit(1)
    }
}
