import XCTest
@testable import ToolboxKit

final class RoamPresenceTests: XCTestCase {
    func testParsesRoomLabels() {
        XCTAssertEqual(RoamRoomLabel.parse("Private Office. Jimmy Fortin. 1 occupants"),
                       RoamRoomLabel(kind: "Private Office", name: "Jimmy Fortin", occupantCount: 1))
        XCTAssertEqual(RoamRoomLabel.parse("Audio Room. Platform. Empty"),
                       RoamRoomLabel(kind: "Audio Room", name: "Platform", occupantCount: 0))
        XCTAssertEqual(RoamRoomLabel.parse("Video Room. Dr. Who. 3 occupants"),
                       RoamRoomLabel(kind: "Video Room", name: "Dr. Who", occupantCount: 3))
    }

    func testRejectsOtherLabels() {
        XCTAssertNil(RoamRoomLabel.parse("Floor. Migration"))
        XCTAssertNil(RoamRoomLabel.parse("Award Case"))
        XCTAssertNil(RoamRoomLabel.parse("Private Office. Jimmy Fortin. Busy"))
    }

    func testMicStates() {
        XCTAssertEqual(RoamMicState.parse("Mute"), .live)
        XCTAssertEqual(RoamMicState.parse("Unmute"), .muted)
        XCTAssertEqual(RoamMicState.parse("Hold to Talk"), .muted)
        XCTAssertEqual(RoamMicState.parse("Talking…"), .live)
        XCTAssertEqual(RoamMicState.parse("No Audio"), .noAudio)
        XCTAssertNil(RoamMicState.parse("Exit"))
        XCTAssertTrue(RoamMicState.canToggle("Unmute"))
        XCTAssertFalse(RoamMicState.canToggle("Hold to Talk"))
    }

    func testWindowTitleAndLobby() {
        XCTAssertEqual(RoamPresence.floor(fromWindowTitle: "Migration — gaiia - Roam"), "Migration")
        XCTAssertNil(RoamPresence.floor(fromWindowTitle: "Roam"))
        XCTAssertEqual(RoamPresence.userName(fromLobbyTitle: "Jimmy Fortin’s Lobby"), "Jimmy Fortin")
        XCTAssertNil(RoamPresence.userName(fromLobbyTitle: "Reception"))
    }

    func testFindsMyRoomAndOthers() {
        let snapshot = RoamWindowSnapshot(
            windowTitle: "Migration — gaiia - Roam",
            lobbyTitle: "Jimmy Fortin’s Lobby",
            rooms: [
                .init(label: "Private Office. Saurabh Thakar. 1 occupants", occupants: ["Saurabh Thakar"]),
                .init(label: "Audio Room. Platform. 4 occupants",
                      occupants: ["Julien Marcil", "Jimmy Fortin", "Julien Marcil", "Alexa Ceja"]),
            ],
            micTitle: "Unmute"
        )
        let p = RoamPresence.make(from: snapshot, fallbackName: "Someone Else")
        XCTAssertEqual(p.floor, "Migration")
        XCTAssertEqual(p.userName, "Jimmy Fortin")
        XCTAssertEqual(p.officeKey, "Private Office. Jimmy Fortin")
        XCTAssertEqual(p.room?.name, "Platform")
        XCTAssertEqual(p.others, ["Julien Marcil", "Alexa Ceja"])
        XCTAssertEqual(p.unnamedOthers, 1)
        XCTAssertEqual(p.mic, .muted)
        XCTAssertTrue(p.canToggleMic)
    }

    func testFallsBackToMacNameWithoutLobby() {
        let snapshot = RoamWindowSnapshot(
            windowTitle: "Migration — gaiia - Roam", lobbyTitle: nil,
            rooms: [.init(label: "Private Office. Jimmy Fortin. 1 occupants", occupants: ["Jimmy Fortin"])],
            micTitle: "Mute"
        )
        let p = RoamPresence.make(from: snapshot, fallbackName: "jimmy fortin")
        XCTAssertEqual(p.room?.kind, "Private Office")
        XCTAssertEqual(p.others, [])
        XCTAssertEqual(p.mic, .live)
    }

    func testListsFloorRoomsWithoutRepeats() {
        let snapshot = RoamWindowSnapshot(
            windowTitle: "Migration — gaiia - Roam", lobbyTitle: nil,
            rooms: [
                .init(label: "Video Room. DSM. 2 occupants", occupants: ["Julien Marcil", "Julien Marcil", "Alexa Ceja"]),
                .init(label: "Private Office. Jimmy Fortin. Empty", occupants: []),
                .init(label: "Video Room. DSM. 2 occupants", occupants: []),
                .init(label: "Floor. Migration", occupants: []),
            ],
            micTitle: nil
        )
        let rooms = RoamFloorRoom.all(from: snapshot)
        XCTAssertEqual(rooms.map(\.id), ["Video Room. DSM", "Private Office. Jimmy Fortin"])
        XCTAssertEqual(rooms[0].occupants, ["Julien Marcil", "Alexa Ceja"])
        XCTAssertFalse(rooms[0].label.isPrivateOffice)
        XCTAssertTrue(rooms[1].label.isPrivateOffice)
    }

    func testIgnoresTheOwnerNameOfAnEmptyOffice() {
        let snapshot = RoamWindowSnapshot(
            windowTitle: "Migration — gaiia - Roam", lobbyTitle: "Jimmy Fortin’s Lobby",
            rooms: [
                .init(label: "Private Office. Jimmy Fortin. Empty", occupants: ["Jimmy Fortin"]),
                .init(label: "Audio Room. Platform. 1 occupants", occupants: ["Jimmy Fortin"]),
            ],
            micTitle: "Unmute"
        )
        let p = RoamPresence.make(from: snapshot, fallbackName: nil)
        XCTAssertEqual(p.room?.key, "Audio Room. Platform")
        XCTAssertEqual(RoamFloorRoom.all(from: snapshot)[0].occupants, [])
    }

    func testNoRoomWhenNotOnShownFloor() {
        let snapshot = RoamWindowSnapshot(
            windowTitle: "Studio — gaiia - Roam", lobbyTitle: "Jimmy Fortin’s Lobby",
            rooms: [.init(label: "Audio Room. Studio. 1 occupants", occupants: ["Ariel Hotz-Garber"])],
            micTitle: nil
        )
        let p = RoamPresence.make(from: snapshot, fallbackName: nil)
        XCTAssertNil(p.room)
        XCTAssertNil(p.mic)
        XCTAssertFalse(p.canToggleMic)
    }
}
