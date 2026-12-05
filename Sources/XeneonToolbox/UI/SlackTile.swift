import SwiftUI
import AppKit
import ToolboxKit

/// Slack unreads per workspace, read from the Slack desktop app with no token:
/// mentions and DMs as a red count, other new messages as a dot. Tap a row to
/// open that workspace in Slack.
struct SlackTile: View {
    @ObservedObject var service: SlackUnreadsService
    var size: TileSize = .s

    private static let accent = Theme.memory
    private static let rowHeight: CGFloat = 48

    var body: some View {
        TileSurface(accent: Self.accent) {
            VStack(alignment: .leading, spacing: 0) {
                TileHeader(title: "Slack", systemImage: "number", accent: Self.accent) {
                    if service.totalMentions > 0 {
                        Text("\(service.totalMentions)").font(.readout(13, .medium)).foregroundStyle(Theme.textFaint)
                    }
                }
                Spacer(minLength: 14).frame(maxHeight: 14)
                if service.status == .ready, !service.workspaces.isEmpty {
                    rows
                } else if service.status == .blocked {
                    accessHelp.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    placeholder.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Spacer(minLength: 0)
                if service.status == .ready, !service.workspaces.isEmpty, !service.slackRunning {
                    footnote("Slack is closed. Counts may be old.")
                }
            }
        }
        .onAppear { service.start() }
        .onDisappear { service.stop() }
    }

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
