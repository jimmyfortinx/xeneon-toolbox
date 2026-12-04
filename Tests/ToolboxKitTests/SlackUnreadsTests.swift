import XCTest
@testable import ToolboxKit

final class SlackUnreadsTests: XCTestCase {
    /// Trimmed copy of a real `root-state.json` (names and IDs made up).
    private let sample = """
    {"appTeams":{"selectedTeamId":null,"teamsByIndex":[]},
     "settings":{"signInMethod":"browser"},
     "webapp":{"teams":{
       "TBBB":{"unreads":{"showBullet":true,"unreadHighlights":0,"unreads":0},"userId":"U2"},
       "TAAA":{"unreads":{"showBullet":true,"unreadHighlights":2,"unreads":5},"userId":"U1"}}},
     "workspaces":{
       "TAAA":{"domain":"alpha","id":"TAAA","name":"Alpha","order":0,
               "icon":{"image_68":"https://example.com/a68.png","image_88":"https://example.com/a88.png"}},
       "TBBB":{"domain":"bravo","id":"TBBB","name":"Bravo","order":1,"icon":{}}},
     "_persist":{"version":1}}
    """

    func testReadsWorkspacesInSidebarOrderWithCounters() throws {
        let list = try XCTUnwrap(SlackDesktopState.parse(Data(sample.utf8)))
        XCTAssertEqual(list.map(\.id), ["TAAA", "TBBB"])
        XCTAssertEqual(list[0].name, "Alpha")
        XCTAssertEqual(list[0].mentions, 2)
        XCTAssertEqual(list[0].unreads, 5)
        XCTAssertEqual(list[0].iconURL?.absoluteString, "https://example.com/a88.png")
        XCTAssertEqual(list[0].link?.absoluteString, "slack://open?team=TAAA")
        XCTAssertTrue(list[0].hasActivity)
        XCTAssertFalse(list[1].hasActivity)
        XCTAssertNil(list[1].iconURL)
    }

    func testWorkspaceWithoutCountersReadsAsZero() throws {
        let json = #"{"workspaces":{"TX":{"id":"TX","name":"X","order":0}}}"#
        let list = try XCTUnwrap(SlackDesktopState.parse(Data(json.utf8)))
        XCTAssertEqual(list.first?.mentions, 0)
        XCTAssertEqual(list.first?.unreads, 0)
    }

    func testRejectsFilesThatAreNotSlackState() {
        XCTAssertNil(SlackDesktopState.parse(Data("not json".utf8)))
        XCTAssertNil(SlackDesktopState.parse(Data(#"{"settings":{}}"#.utf8)))
    }

    func testSignedOutAppHasNoWorkspaces() throws {
        let list = try XCTUnwrap(SlackDesktopState.parse(Data(#"{"workspaces":{}}"#.utf8)))
        XCTAssertTrue(list.isEmpty)
    }

    func testLooksInAppStoreContainerFirst() {
        let files = SlackDesktopState.candidateFiles(home: URL(fileURLWithPath: "/Users/me"))
        XCTAssertEqual(files.map(\.path), [
            "/Users/me/Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Application Support/Slack/storage/root-state.json",
            "/Users/me/Library/Application Support/Slack/storage/root-state.json",
        ])
    }
}
