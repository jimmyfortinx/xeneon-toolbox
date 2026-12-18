import Foundation

/// Waits for the set of connected displays to stop changing.
///
/// A dock or hub brings its monitors online one at a time, sometimes seconds
/// apart. macOS restores a saved arrangement only for a set of displays it has
/// seen before, and it rejects the saved arrangement while the Toolbox's virtual
/// screen is present. Creating that screen between two monitors makes macOS put
/// the later ones in a default layout and resolution. So the screen is created
/// only once the set has been quiet for `quietPeriod`.
public struct DisplaySetQuietWindow {
    public let quietPeriod: TimeInterval
    private var lastSet: Set<UInt32>?
    private var lastChange = -TimeInterval.infinity

    public init(quietPeriod: TimeInterval) {
        self.quietPeriod = quietPeriod
    }

    /// Records the displays seen at `now` and returns how many seconds are left
    /// before the set counts as quiet (0 when it already is). The first set seen
    /// counts as settled: at launch the displays are usually already in place.
    public mutating func observe(_ displays: Set<UInt32>, at now: TimeInterval) -> TimeInterval {
        if let lastSet, lastSet != displays { lastChange = now }
        lastSet = displays
        return max(0, lastChange + quietPeriod - now)
    }
}
