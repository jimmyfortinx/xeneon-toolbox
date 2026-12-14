import XCTest
@testable import ToolboxKit

final class BoardShapeTests: XCTestCase {
    func testEdgeStripGetsEightByTwo() {
        // 2560 × 720 minus the nav rail and padding.
        XCTAssertEqual(BoardShape.fitting(width: 2400, height: 680), .strip)
    }

    func testIPadGetsFourByFour() {
        // Sidecar on a 12.9" iPad: 1334 × 1000 points.
        XCTAssertEqual(BoardShape.fitting(width: 1200, height: 960), .square)
        // A 16:9 monitor is not a strip either.
        XCTAssertEqual(BoardShape.fitting(width: 1800, height: 1000), .square)
    }

    func testBothShapesHoldTheSameBoard() {
        XCTAssertEqual(BoardShape.strip.capacity, BoardShape.square.capacity)
    }

    func testEmptySizeFallsBackToStrip() {
        XCTAssertEqual(BoardShape.fitting(width: 0, height: 0), .strip)
    }

    func testDefaultBoardFitsFourByFour() {
        // The default board: clock tall, then smalls and wides.
        let sizes: [(String, Int, Int)] = [
            ("clock", 1, 2), ("cpu", 1, 1), ("gpu", 1, 1), ("memory", 1, 1), ("network", 2, 1),
            ("storage", 1, 1), ("power", 1, 1), ("upNext", 2, 1), ("tasks", 1, 1),
            ("thermals", 1, 1), ("dock", 2, 1), ("nowPlaying", 1, 1),
        ]
        let items = sizes.map { PackedItem(id: $0.0, columns: $0.1, rows: $0.2) }
        let r = GridPacker.pack(items, columns: BoardShape.square.columns, rows: BoardShape.square.rows)
        XCTAssertTrue(r.overflow.isEmpty)
        XCTAssertEqual(r.placed["network"], GridSlot(column: 1, row: 1, columns: 2, rows: 1))
    }
}

final class SidecarDisplayTests: XCTestCase {
    func testSidecarEDIDIsAnIPad() {
        XCTAssertTrue(SidecarDisplay.isIPad(vendor: 1_633_775_724, model: 1_766_875_492, name: nil))
    }

    func testSidecarNameIsAnIPad() {
        XCTAssertTrue(SidecarDisplay.isIPad(vendor: 0, model: 0, name: "Sidecar Display (AirPlay)"))
    }

    func testOtherDisplaysAreNot() {
        XCTAssertFalse(SidecarDisplay.isIPad(vendor: 1552, model: 41055, name: "Built-in Retina Display"))
        XCTAssertFalse(SidecarDisplay.isIPad(vendor: 3672, model: 60672, name: "XENEON EDGE"))
    }
}
