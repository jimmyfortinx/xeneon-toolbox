import SwiftUI
import AppKit
import ToolboxKit

/// The Apple Mail inbox of every account, newest first, unread marked with a
/// dot right of the sender. Tap a message to open it (in Gmail for Google accounts, in Mail otherwise).
struct MailTile: View {
    @ObservedObject var service: MailService
    var size: TileSize = .s

    private static let rowHeight: CGFloat = 57
    private static let rowSpacing: CGFloat = 6
    /// One colour per account, so two inboxes read apart at a glance.
    private static let accountColors: [Color] = [Theme.ice, Theme.accent, Theme.gpu, Theme.netDown, Theme.memory]
    private var wide: Bool { size.columns > 1 }

    var body: some View {
        TileSurface(accent: Theme.ice) {
            VStack(alignment: .leading, spacing: 0) {
                TileHeader(title: "Mail", systemImage: "envelope.fill", accent: Theme.ice) {
                    if service.status == .ready {
                        Text("\(service.unreadTotal)").font(.readout(13, .medium)).foregroundStyle(Theme.textFaint)
                    }
                }
                Spacer(minLength: 14).frame(maxHeight: 14)
                GeometryReader { geo in
                    content(fitting: geo.size.height)
                }
            }
        }
        .onAppear { service.start() }
    }

    @ViewBuilder private func content(fitting height: CGFloat) -> some View {
        let fit = max(1, Int((height + Self.rowSpacing) / (Self.rowHeight + Self.rowSpacing)))
        if service.status == .ready, !service.rows.isEmpty {
            VStack(alignment: .leading, spacing: Self.rowSpacing) {
                ForEach(service.rows.prefix(fit)) { row(for: $0) }
                Spacer(minLength: 0)
            }
        } else {
            placeholder.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var placeholder: some View {
        VStack(spacing: 10) {
            switch service.status {
            case .ready:
                Image(systemName: "checkmark").font(.system(size: 28, weight: .semibold)).foregroundStyle(Theme.netDown)
                Text("Inbox is empty").font(.deck(14)).foregroundStyle(Theme.textSecondary)
            case .starting:
                Image(systemName: "envelope").font(.system(size: 28)).foregroundStyle(Theme.textFaint)
                Text("Opening Mail…").font(.deck(14)).foregroundStyle(Theme.textSecondary)
            case .noAccounts:
                Image(systemName: "envelope.badge.person.crop").font(.system(size: 28)).foregroundStyle(Theme.textFaint)
                Text("Add your accounts in Apple Mail").font(.deck(14)).foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            case .notAuthorized:
                Image(systemName: "lock").font(.system(size: 28)).foregroundStyle(Theme.warning)
                Text("Allow Xeneon Toolbox to control Mail").font(.deck(14)).foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                Button {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Text("Open Settings").font(.deck(13, .semibold)).foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 14).frame(height: 36)
                        .background(Capsule().fill(Theme.ice.opacity(0.18)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.pressable)
            case .failed(let message):
                Image(systemName: "exclamationmark.circle").font(.system(size: 28)).foregroundStyle(Theme.warning)
                Text(message).font(.deck(13)).foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center).lineLimit(3)
            }
        }
        .padding(.horizontal, 8)
    }

    private func row(for m: MailRow) -> some View {
        Button {
            if let url = m.link { NSWorkspace.shared.open(url) }
        } label: {
            // Laid out like the T3 Code tile: the unread dot sits right of the
            // sender; the age goes in the subtitle, or under the dot when wide.
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(m.sender).font(.deck(wide ? 15 : 14, .medium))
                            .foregroundStyle(m.unread ? Theme.textPrimary : Theme.textSecondary).lineLimit(1)
                        Spacer(minLength: 0)
                        if !wide, m.unread { unreadDot(m) }
                    }
                    HStack(spacing: 0) {
                        Text(m.subject).lineLimit(1)
                        if !wide { Text(" · \(T3ThreadsTile.age(m.received))").fixedSize() }
                    }
                    .font(.deck(12)).foregroundStyle(Theme.textFaint)
                }
                if wide {
                    VStack(alignment: .trailing, spacing: 4) {
                        if m.unread { unreadDot(m, size: 10) }
                        Text(T3ThreadsTile.age(m.received)).font(.deck(12)).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(height: Self.rowHeight)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.05)))
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.pressable)
    }

    /// With several accounts the dot takes the account's colour.
    private func unreadDot(_ m: MailRow, size: CGFloat = 9) -> some View {
        Circle()
            .fill(service.accountCount > 1 ? Self.accountColors[m.accountIndex % Self.accountColors.count] : Theme.ice)
            .frame(width: size, height: size)
    }
}
