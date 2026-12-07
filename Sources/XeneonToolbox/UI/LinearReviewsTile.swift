import SwiftUI
import AppKit
import ToolboxKit

/// Linear › Reviews › Needs your review: the pull requests waiting on you,
/// with the filter you saved in Linear. Newest first; the change type in grey
/// like Linear shows it, the repository and age below, failing checks and the
/// author on the right. Tap a row to open the review in Linear.
struct LinearReviewsTile: View {
    @ObservedObject var service: LinearReviewsService
    var size: TileSize = .s

    static let accent = Color(hex: 0x8F98F5)   // Linear's indigo, lifted for the dark board
    private static let rowHeight: CGFloat = 57
    private static let rowSpacing: CGFloat = 6
    private var wide: Bool { size.columns > 1 }

    var body: some View {
        TileSurface(accent: Self.accent) {
            VStack(alignment: .leading, spacing: 0) {
                TileHeader(title: "Reviews", systemImage: "arrow.triangle.pull", accent: Self.accent) {
                    if service.status == .ready {
                        Text("\(service.reviews.count)").font(.readout(13, .medium)).foregroundStyle(Theme.textFaint)
                    }
                }
                Spacer(minLength: 14).frame(maxHeight: 14)
                GeometryReader { geo in
                    content(fitting: geo.size.height)
                }
            }
        }
        .onAppear { service.start() }
        .onDisappear { service.stop() }
    }

    @ViewBuilder private func content(fitting height: CGFloat) -> some View {
        let note = footnote
        let noteHeight: CGFloat = note == nil ? 0 : 26
        let fit = max(1, Int((height - noteHeight + Self.rowSpacing) / (Self.rowHeight + Self.rowSpacing)))
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            if service.status == .ready, !service.reviews.isEmpty {
                ForEach(service.reviews.prefix(fit)) { row($0) }
                Spacer(minLength: 0)
            } else {
                placeholder.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let note {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.warning)
                    Text(note).font(.deck(12)).foregroundStyle(Theme.textFaint).lineLimit(1)
                }
                .frame(height: 20)
            }
        }
    }

    /// Shown when the saved filter uses a field the tile cannot apply.
    private var footnote: String? {
        guard service.status == .ready, let field = service.unsupportedFilter.first else { return nil }
        let name = field.replacingOccurrences(of: "FilterValues", with: "")
        return "Filter on \(name) not applied here"
    }

    private func row(_ r: LinearReview) -> some View {
        Button { service.open(r) } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    title(r).lineLimit(1)
                    Text(subtitle(r)).font(.deck(12)).foregroundStyle(Theme.textFaint).lineLimit(1)
                }
                Spacer(minLength: 0)
                if let symbol = Self.checkSymbol(r.checkStatus) {
                    Image(systemName: symbol.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(symbol.color)
                }
                avatar(r)
                if wide {
                    Text(Self.age(r.openedAt)).font(.deck(12)).foregroundStyle(Theme.textSecondary)
                        .frame(minWidth: 26, alignment: .trailing)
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

    private func title(_ r: LinearReview) -> Text {
        let parts = r.titleParts
        let size: CGFloat = wide ? 15 : 14
        let text = Text(parts.text).font(.deck(size, .medium)).foregroundColor(Theme.textPrimary)
        guard let kind = parts.kind else { return text }
        return Text(kind + " ").font(.deck(size, .medium)).foregroundColor(Theme.textFaint) + text
    }

    private func subtitle(_ r: LinearReview) -> String {
        var parts = [r.repository]
        if !wide { parts.append(Self.age(r.openedAt)) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func avatar(_ r: LinearReview) -> some View {
        AsyncImage(url: r.authorAvatarURL) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Text(String((r.authorName ?? "?").prefix(1)).uppercased()).font(.deck(11, .semibold))
                    .foregroundStyle(Self.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Self.accent.opacity(0.14))
            }
        }
        .frame(width: 24, height: 24)
        .clipShape(Circle())
    }

    /// Linear's list shows a clock while checks run and a red cross when they fail.
    static func checkSymbol(_ status: String?) -> (name: String, color: Color)? {
        switch status {
        case "failure", "failed", "error": return ("xmark.circle.fill", Theme.critical)
        case "pending", "inProgress", "queued": return ("clock", Theme.textFaint)
        default: return nil
        }
    }

    @ViewBuilder private var placeholder: some View {
        VStack(spacing: 10) {
            Image(systemName: placeholderSymbol).font(.system(size: 28, weight: .semibold))
                .foregroundStyle(service.status == .ready ? Color(hex: 0x6EE7B7) : Theme.textFaint)
            Text(placeholderText).font(.deck(14)).foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .onTapGesture { if service.status != .loading { service.openLinear() } }
    }

    private var placeholderSymbol: String {
        switch service.status {
        case .ready: return "checkmark"
        case .loading: return "arrow.triangle.pull"
        case .offline: return "wifi.slash"
        case .unreadable: return "exclamationmark.triangle"
        case .notInstalled, .signedOut: return "person.crop.circle.badge.questionmark"
        }
    }

    private var placeholderText: String {
        switch service.status {
        case .ready: return "Nothing to review"
        case .loading: return "Reading Linear…"
        case .notInstalled: return "Install and open the Linear app"
        case .signedOut: return "Sign in to the Linear app"
        case .unreadable: return "Linear changed its data. Update Xeneon Toolbox."
        case .offline: return "Can't reach Linear"
        }
    }

    static func age(_ date: Date?, now: Date = Date()) -> String {
        T3ThreadsTile.age(date, now: now)
    }
}
