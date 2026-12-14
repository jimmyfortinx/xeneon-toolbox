import Foundation

/// Counts the tiles that show a shared service, so the service stops only when
/// the last one goes away. SwiftUI can show two copies of a tile at once (the
/// copy that follows the finger while dragging, or the board of another
/// screen), and the second copy's `onDisappear` may come after the first one's
/// `onAppear`: stopping on every `onDisappear` would stop a service that a
/// visible tile still needs.
public struct TileUsers: Equatable, Sendable {
    public private(set) var count = 0

    public init() {}

    /// A tile appeared. True when it is the first one: start the service.
    public mutating func add() -> Bool {
        count += 1
        return count == 1
    }

    /// A tile disappeared. True when it was the last one: stop the service.
    /// An extra call (no tile left) changes nothing.
    public mutating func remove() -> Bool {
        guard count > 0 else { return false }
        count -= 1
        return count == 0
    }
}
