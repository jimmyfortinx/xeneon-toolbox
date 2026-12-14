import XCTest
@testable import ToolboxKit

final class TileUsersTests: XCTestCase {
    func testFirstTileStartsAndLastTileStops() {
        var users = TileUsers()
        XCTAssertTrue(users.add())
        XCTAssertTrue(users.remove())
    }

    func testDraggedCopyDisappearingKeepsTheService() {
        // The board's tile is shown, the drag adds a copy, the drop removes it.
        var users = TileUsers()
        XCTAssertTrue(users.add())
        XCTAssertFalse(users.add())
        XCTAssertFalse(users.remove())
        XCTAssertEqual(users.count, 1)
    }

    func testNewTileAppearingBeforeTheOldOneLeaves() {
        // Moving to another screen's board: the new tile can appear first.
        var users = TileUsers()
        _ = users.add()
        XCTAssertFalse(users.add())
        XCTAssertFalse(users.remove())
        XCTAssertTrue(users.remove())
    }

    func testExtraRemoveChangesNothing() {
        var users = TileUsers()
        XCTAssertFalse(users.remove())
        XCTAssertTrue(users.add())
    }
}
