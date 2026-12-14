import Foundation

/// The dashboard grid for a screen's shape: 8×2 on the Edge's ultrawide strip,
/// 4×4 on a squarer screen such as an iPad. Both hold 16 cells.
public struct BoardShape: Equatable, Sendable {
    public let columns: Int
    public let rows: Int

    public static let strip = BoardShape(columns: 8, rows: 2)
    public static let square = BoardShape(columns: 4, rows: 4)

    public var capacity: Int { columns * rows }

    /// Picks the grid whose cells come out closest to the Edge's (about 0.9:1).
    /// A board area at least twice as wide as tall is a strip.
    public static func fitting(width: Double, height: Double) -> BoardShape {
        guard width > 0, height > 0 else { return .strip }
        return width / height >= 2 ? .strip : .square
    }
}

/// Spots an iPad used as a Sidecar display. macOS gives it the EDID vendor
/// 'aapl' and the model 'iPad' (as four-character codes) and names it
/// "Sidecar Display".
public enum SidecarDisplay {
    public static let vendorNumber: UInt32 = 0x6161_706C   // "aapl"
    public static let modelNumber: UInt32 = 0x6950_6164    // "iPad"

    public static func isIPad(vendor: UInt32, model: UInt32, name: String?) -> Bool {
        if vendor == vendorNumber && model == modelNumber { return true }
        return name?.localizedCaseInsensitiveContains("Sidecar") == true
    }
}
