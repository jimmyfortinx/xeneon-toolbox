import SwiftUI
import AppKit
import ToolboxKit

/// T3 Code threads that want attention, like T3's sidebar: newest first, a
/// status icon on the right (or the age on the wide tile when there is none).
/// Tap a row to open the thread in T3 Code.
struct T3ThreadsTile: View {
    @ObservedObject var service: T3ThreadsService
    var size: TileSize = .s

    private static let rowHeight: CGFloat = 57
    private static let rowSpacing: CGFloat = 6
    private var wide: Bool { size.columns > 1 }

    var body: some View {
        TileSurface(accent: Theme.gpu) {
            VStack(alignment: .leading, spacing: 0) {
                TileHeader(title: "Threads", systemImage: "bubble.left.and.text.bubble.right.fill", accent: Theme.gpu) {
                    if service.loaded {
                        Text("\(service.rows.count)").font(.readout(13, .medium)).foregroundStyle(Theme.textFaint)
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
        let problemHeight: CGFloat = service.problems.isEmpty ? 0 : 26
        let fit = max(1, Int((height - problemHeight + Self.rowSpacing) / (Self.rowHeight + Self.rowSpacing)))
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            if service.rows.isEmpty {
                placeholder.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ForEach(service.rows.prefix(fit)) { row(for: $0) }
                Spacer(minLength: 0)
            }
            if let problem = service.problems.first {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.warning)
                    Text(problem).font(.deck(12)).foregroundStyle(Theme.textFaint).lineLimit(1)
                }
                .frame(height: 20)
            }
        }
    }

    @ViewBuilder private var placeholder: some View {
        VStack(spacing: 10) {
            if service.loaded {
                Image(systemName: "checkmark").font(.system(size: 28, weight: .semibold)).foregroundStyle(Self.color(.completed))
                Text("Nothing to review").font(.deck(14)).foregroundStyle(Theme.textSecondary)
            } else {
                Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 28)).foregroundStyle(Theme.textFaint)
                Text("Open T3 Code to see your threads").font(.deck(14)).foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func row(for t: T3ThreadRow) -> some View {
        Button {
            if let url = t.link { NSWorkspace.shared.open(url) }
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(t.title).font(.deck(wide ? 15 : 14, .medium)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                        Spacer(minLength: 0)
                        if !wide, let b = t.badge { badgeIcon(b) }
                    }
                    subtitle(t)
                }
                if wide {
                    VStack(alignment: .trailing, spacing: 4) {
                        if let b = t.badge { badgeIcon(b, size: 15) }
                        else { Text(Self.age(t.updatedAt)).font(.deck(12)).foregroundStyle(Theme.textSecondary) }
                        if let pr = t.pullRequestNumber { prLabel(pr, open: t.pullRequestOpen) }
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

    @ViewBuilder private func subtitle(_ t: T3ThreadRow) -> some View {
        HStack(spacing: 0) {
            if wide {
                Text([t.project, t.environmentLabel].filter { !$0.isEmpty }.joined(separator: " · "))
            } else {
                Text([t.project, Self.age(t.updatedAt)].filter { !$0.isEmpty }.joined(separator: " · "))
                if let pr = t.pullRequestNumber {
                    Text(" · ")
                    prLabel(pr, open: t.pullRequestOpen)
                }
            }
        }
        .font(.deck(12)).foregroundStyle(Theme.textFaint).lineLimit(1)
    }

    private func prLabel(_ number: Int, open: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.triangle.pull").font(.system(size: 10, weight: .semibold))
            Text("\(number)").font(.readout(12, .medium))
        }
        .foregroundStyle(open ? Theme.gpu : Theme.textFaint)
    }

    private func badgeIcon(_ b: T3ThreadBadge, size: CGFloat = 14) -> some View {
        Image(systemName: Self.symbol(b)).font(.system(size: size, weight: .semibold))
            .foregroundStyle(Self.color(b))
    }

    static func symbol(_ b: T3ThreadBadge) -> String {
        switch b {
        case .input: return "ellipsis.bubble"
        case .approval: return "exclamationmark.shield"
        case .plan: return "list.bullet"
        case .woke: return "alarm"
        case .completed: return "checkmark.circle"
        case .failed: return "exclamationmark.triangle"
        }
    }

    /// T3 Code's own status colours (Tailwind *-300 on dark).
    static func color(_ b: T3ThreadBadge) -> Color {
        switch b {
        case .input: return Color(hex: 0xA5B4FC)      // indigo
        case .approval: return Color(hex: 0xFCD34D)   // amber
        case .plan: return Color(hex: 0xC4B5FD)       // violet
        case .woke: return Color(hex: 0xFFB900)       // T3 warning
        case .completed: return Color(hex: 0x6EE7B7)  // emerald
        case .failed: return Color(hex: 0xFCA5A5)     // red
        }
    }

    /// Compact relative age, like T3's sidebar: now, 11m, 1h, 2d, 3w.
    static func age(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let s = max(0, now.timeIntervalSince(date))
        switch s {
        case ..<60: return "now"
        case ..<3600: return "\(Int(s / 60))m"
        case ..<86_400: return "\(Int(s / 3600))h"
        case ..<(7 * 86_400): return "\(Int(s / 86_400))d"
        default: return "\(Int(s / (7 * 86_400)))w"
        }
    }
}

/// Settings: remote T3 Code servers for the Threads tile. Pair one with a code
/// from T3 › Settings › Authorized clients › Create link; the app then renews
/// its access on its own. A token from `t3 auth session issue` works too.
struct T3RemoteSettings: View {
    @ObservedObject var service: T3ThreadsService
    @State private var origin = ""
    @State private var token = ""
    @State private var adding = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(service.remotes) { r in
                HStack(spacing: 8) {
                    Image(systemName: "server.rack").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.gpu)
                    Text(r.origin).font(.deck(14, .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    Spacer(minLength: 0)
                    Button { service.removeRemote(r.id) } label: {
                        Text("Remove").font(.deck(13, .semibold)).foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 12).frame(height: 36)
                            .background(Capsule().fill(Color.white.opacity(0.06)))
                            .contentShape(Capsule())
                    }.buttonStyle(.pressable)
                }
            }
            field("https://t3.example.com", text: $origin, secure: false)
            field("Pairing code or link (T3 › Authorized clients › Create link)", text: $token, secure: true)
            HStack(spacing: 10) {
                if let error {
                    Text(error).font(.deck(12)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button {
                    adding = true; error = nil
                    Task {
                        let failure = await service.addRemote(origin: origin, credential: token)
                        adding = false
                        error = failure
                        if failure == nil { origin = ""; token = "" }
                    }
                } label: {
                    Label(adding ? "Pairing…" : "Add server", systemImage: "plus").font(.deck(14, .semibold)).foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 14).frame(height: 40)
                        .background(Capsule().fill(Theme.gpu.opacity(0.18)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.pressable)
                .disabled(adding || token.isEmpty)
            }
            ForEach(service.problems, id: \.self) { p in
                Text(p).font(.deck(12)).foregroundStyle(Theme.warning)
            }
        }
    }

    private func field(_ prompt: String, text: Binding<String>, secure: Bool) -> some View {
        Group {
            if secure { SecureField(prompt, text: text) } else { TextField(prompt, text: text) }
        }
        .textFieldStyle(.plain).font(.deck(14)).foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, 12).frame(height: 42)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Theme.stroke, lineWidth: 1))
    }
}
