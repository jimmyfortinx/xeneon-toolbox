import XCTest
@testable import XeneonTouchCore

final class DisplaySetQuietWindowTests: XCTestCase {
    func testFirstSetIsSettled() {
        var window = DisplaySetQuietWindow(quietPeriod: 4)
        XCTAssertEqual(window.observe([1, 2], at: 100), 0)
    }

    func testChangeStartsTheWait() {
        var window = DisplaySetQuietWindow(quietPeriod: 4)
        _ = window.observe([1], at: 100)
        XCTAssertEqual(window.observe([1, 3], at: 200), 4)
        XCTAssertEqual(window.observe([1, 3], at: 201.5), 2.5)
        XCTAssertEqual(window.observe([1, 3], at: 204), 0)
    }

    func testLaterMonitorRestartsTheWait() {
        // The hub brings the Edge up first and the main monitor 0.8 s later.
        var window = DisplaySetQuietWindow(quietPeriod: 4)
        _ = window.observe([1], at: 0)
        XCTAssertEqual(window.observe([1, 3], at: 10), 4)
        XCTAssertEqual(window.observe([1, 3, 2], at: 10.8), 4)
        XCTAssertEqual(window.observe([1, 3, 2], at: 14), 0.8, accuracy: 1e-9)
        XCTAssertEqual(window.observe([1, 3, 2], at: 14.8), 0)
    }

    func testUnplugCountsAsAChange() {
        var window = DisplaySetQuietWindow(quietPeriod: 4)
        _ = window.observe([1, 2, 3], at: 0)
        XCTAssertEqual(window.observe([1], at: 50), 4)
    }
}
