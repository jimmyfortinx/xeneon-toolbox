import CommonCrypto
import XCTest
@testable import ToolboxKit

final class SlackActivityTests: XCTestCase {
    // MARK: - Session

    func testReadsSignedInWorkspacesInSidebarOrder() {
        let config = """
        {"orderedTeamIds":["TB","TA"],"teams":{
          "TA":{"id":"TA","name":"Alpha","domain":"alpha","url":"https://alpha.slack.com/","user_id":"U1",
                "token":"xoxc-aaa","icon":{"image_88":"https://example.com/a.png"}},
          "TB":{"id":"TB","name":"Bravo","domain":"bravo","user_id":"U2","token":"xoxc-bbb"},
          "TC":{"id":"TC","name":"No token","domain":"c","user_id":"U3"}}}
        """
        let teams = SlackTeamSession.Parse.teams(localConfig: config)
        XCTAssertEqual(teams.map(\.id), ["TB", "TA"])
        XCTAssertEqual(teams[1].apiBase.absoluteString, "https://alpha.slack.com/api/")
        XCTAssertEqual(teams[0].apiBase.absoluteString, "https://bravo.slack.com/api/")
        XCTAssertEqual(teams[1].userId, "U1")
        XCTAssertEqual(teams[1].iconURL?.absoluteString, "https://example.com/a.png")
    }

    func testNoSessionWhenLocalConfigIsMissingOrBroken() {
        XCTAssertTrue(SlackTeamSession.Parse.teams(localConfig: "").isEmpty)
        XCTAssertTrue(SlackTeamSession.Parse.teams(localConfig: #"{"teams":{}}"#).isEmpty)
    }

    // MARK: - Cookie

    func testDecryptsAChromiumV24Cookie() throws {
        let password = Data("not-the-real-key".utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        _ = ".slack.com".withCString { CC_SHA256($0, CC_LONG(strlen($0)), &digest) }
        let encrypted = try XCTUnwrap(SlackCookieCrypto.encrypt("xoxd-abc%2Fdef", password: password, hostDigest: Data(digest)))
        XCTAssertEqual(SlackCookieCrypto.decrypt(encrypted, password: password, databaseVersion: 24), "xoxd-abc%2Fdef")
        XCTAssertNil(SlackCookieCrypto.decrypt(encrypted, password: Data("wrong".utf8), databaseVersion: 24))
    }

    func testDecryptsAnOlderCookieWithoutHostDigest() throws {
        let password = Data("k".utf8)
        let encrypted = try XCTUnwrap(SlackCookieCrypto.encrypt("xoxd-1", password: password, hostDigest: nil))
        XCTAssertEqual(SlackCookieCrypto.decrypt(encrypted, password: password, databaseVersion: 20), "xoxd-1")
    }

    func testKeychainAccountMatchesTheSlackBuild() {
        let direct = URL(fileURLWithPath: "/Users/me/Library/Application Support/Slack")
        let appStore = URL(fileURLWithPath: "/Users/me/Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Application Support/Slack")
        XCTAssertEqual(SlackCookieCrypto.keychainAccounts(appDirectory: direct).first, "Slack Key")
        XCTAssertEqual(SlackCookieCrypto.keychainAccounts(appDirectory: appStore).first, "Slack App Store Key")
    }

    func testCookieHeaderValueIsEncodedOnce() {
        XCTAssertEqual(SlackCookieCrypto.headerValue("xoxd-a%2Fb"), "xoxd-a%2Fb")
        XCTAssertEqual(SlackCookieCrypto.headerValue("xoxd-a/b+c="), "xoxd-a%2Fb%2Bc%3D")
    }

    // MARK: - Activity feed

    /// The shapes Slack's `activity.feed` returns (IDs and timestamps made up).
    private let feed = """
    {"ok":true,"items":[
     {"is_unread":true,"feed_ts":"1700000500.000000","key":"k-bot","item":{"type":"bot_dm_bundle",
       "bundle_info":{"unread_count":1,"payload":{"message":{"ts":"1700000500.000100","channel":"D1"}}}}},
     {"is_unread":true,"feed_ts":"1700000400.000000","key":"k-chan","item":{"type":"channel",
       "bundle_info":{"payload":{"channel_entry":{"latest_message":{"ts":"1700000400.000100","channel":"C1"},"unread_msg_count":3}}}}},
     {"is_unread":true,"feed_ts":"1700000600.000000","key":"k-thread","item":{"type":"thread_v2",
       "bundle_info":{"payload":{"thread_entry":{"channel_id":"C2","latest_ts":"1700000600.000100",
         "thread_ts":"1700000000.000100","unread_msg_count":2,"min_unread_ts":"1700000550.000100"}}}}},
     {"is_unread":true,"feed_ts":"1700000100.000000","key":"k-me","item":{"type":"at_user",
       "message":{"ts":"1700000100.000100","channel":"C3","is_broadcast":false,"thread_ts":"1700000100.000100","author_user_id":"U9"}}},
     {"is_unread":true,"feed_ts":"1700000200.000000","key":"k-team","item":{"type":"at_user_group",
       "message":{"ts":"1700000200.000100","channel":"C4","is_broadcast":false,"author_user_id":"U8"}}},
     {"is_unread":false,"feed_ts":"1700000900.000000","key":"k-read","item":{"type":"at_user",
       "message":{"ts":"1700000900.000100","channel":"C5"}}},
     {"is_unread":true,"feed_ts":"1700000300.000000","key":"k-react","item":{"type":"message_reaction",
       "message":{"ts":"1700000300.000100","channel":"C6"},"reaction":{"user":"U7","name":"tada"}}}
    ]}
    """

    func testUnreadEntriesWithMentionsFirstThenNewestFirst() throws {
        guard case .items(let refs) = SlackActivityFeed.parse(Data(feed.utf8)) else { return XCTFail("not parsed") }
        XCTAssertEqual(refs.map(\.key), ["k-team", "k-me", "k-thread", "k-bot", "k-chan", "k-react"])
        XCTAssertEqual(refs.map(\.kind), [.groupMention, .mention, .thread, .botDM, .channel, .reaction])
    }

    func testEntriesPointAtTheMessageToShow() throws {
        guard case .items(let refs) = SlackActivityFeed.parse(Data(feed.utf8)) else { return XCTFail("not parsed") }
        let byKey = Dictionary(uniqueKeysWithValues: refs.map { ($0.key, $0) })
        let thread = try XCTUnwrap(byKey["k-thread"])
        XCTAssertEqual(thread.channelId, "C2")
        XCTAssertEqual(thread.ts, "1700000600.000100")
        XCTAssertEqual(thread.threadTs, "1700000000.000100")
        XCTAssertEqual(thread.unreadCount, 2)
        XCTAssertEqual(byKey["k-chan"]?.unreadCount, 3)
        // A mention that starts its own thread is not a reply.
        XCTAssertNil(byKey["k-me"]?.threadTs)
        XCTAssertEqual(byKey["k-react"]?.reactionName, "tada")
        XCTAssertEqual(byKey["k-react"]?.reactionUserId, "U7")
    }

    func testFeedErrors() {
        XCTAssertEqual(SlackActivityFeed.parse(Data(#"{"ok":false,"error":"invalid_auth"}"#.utf8)), .unauthorized)
        XCTAssertEqual(SlackActivityFeed.parse(Data(#"{"ok":false,"error":"ratelimited"}"#.utf8)), .invalid)
        XCTAssertEqual(SlackActivityFeed.parse(Data("<html>".utf8)), .invalid)
    }

    // MARK: - Messages, people, conversations

    func testPicksTheReplyNotTheThreadStart() throws {
        let json = """
        {"ok":true,"messages":[
          {"ts":"1.000","text":"parent","user":"U1"},
          {"ts":"2.000","text":"the reply","user":"U2","thread_ts":"1.000"}]}
        """
        let m = try XCTUnwrap(try SlackAPI.message(Data(json.utf8), ts: "2.000").get())
        XCTAssertEqual(m.text, "the reply")
        XCTAssertEqual(m.userId, "U2")
    }

    func testBotMessageNamesItself() throws {
        let json = """
        {"ok":true,"messages":[{"ts":"3.000","text":"Build passed","bot_id":"B1",
          "bot_profile":{"name":"CI","icons":{"image_48":"https://example.com/ci.png"}}}]}
        """
        let m = try XCTUnwrap(try SlackAPI.message(Data(json.utf8), ts: "3.000").get())
        XCTAssertNil(m.userId)
        XCTAssertEqual(m.botName, "CI")
        XCTAssertEqual(m.botIconURL?.absoluteString, "https://example.com/ci.png")
    }

    func testPersonPrefersDisplayName() throws {
        let json = #"{"ok":true,"user":{"name":"jdoe","real_name":"Jane Doe","profile":{"display_name":"","real_name":"Jane Doe","image_72":"https://example.com/j.png"}}}"#
        let p = try SlackAPI.person(Data(json.utf8)).get()
        XCTAssertEqual(p.name, "Jane Doe")
        XCTAssertEqual(p.avatarURL?.absoluteString, "https://example.com/j.png")
    }

    func testConversationKinds() throws {
        let im = try SlackAPI.conversation(Data(#"{"ok":true,"channel":{"id":"D1","is_im":true,"user":"U5"}}"#.utf8)).get()
        XCTAssertEqual(im.imUserId, "U5")
        XCTAssertNil(im.name)
        let channel = try SlackAPI.conversation(Data(#"{"ok":true,"channel":{"id":"C1","name":"general"}}"#.utf8)).get()
        XCTAssertEqual(channel.name, "general")
        XCTAssertEqual(SlackMissedMessage.place(kind: .thread, conversation: channel, isThread: true), "Thread in #general")
        XCTAssertEqual(SlackMissedMessage.place(kind: .mention, conversation: channel, isThread: false), "Mentioned you in #general")
        XCTAssertEqual(SlackMissedMessage.place(kind: .channel, conversation: im, isThread: false), "Direct message")
    }

    func testLinkOpensTheConversationInSlack() {
        let url = SlackMissedMessage.link(team: "T1", channel: "C2", ts: "2.000", threadTs: "1.000")
        XCTAssertEqual(url?.absoluteString, "slack://channel?team=T1&id=C2&message=1.000&thread_ts=1.000")
    }

    // MARK: - Text

    func testMarkupBecomesReadableText() {
        let text = "<@U1> and <!subteam^S1|@migration> see <#C1> and <https://example.com|the doc>\n:white_check_mark: done &amp; <!here>"
        let plain = SlackText.plain(text) { ref in
            switch ref {
            case .user("U1"): return "Jimmy"
            case .channel("C1"): return "general"
            default: return nil
            }
        }
        XCTAssertEqual(plain, "@Jimmy and @migration see #general and the doc ✅ done & @here")
    }

    func testUnknownReferencesAndEmojiStayReadable() {
        XCTAssertEqual(SlackText.plain("<@U404> :custom_party: :+1::skin-tone-3:") { _ in nil }, "@someone :custom_party: 👍")
        XCTAssertEqual(SlackText.plain("time 10:30: ok") { _ in nil }, "time 10:30: ok")
    }

    // MARK: - Real-time

    func testEventsThatMayChangeTheList() {
        let me = "U1"
        func classify(_ json: String, watched: Set<String> = []) -> SlackRealtime.Event {
            SlackRealtime.classify(json, userId: me, watched: watched)
        }
        XCTAssertEqual(classify(#"{"type":"hello"}"#), .hello)
        XCTAssertEqual(classify(#"{"type":"goodbye"}"#), .goodbye)
        XCTAssertEqual(classify(#"{"type":"channel_marked","channel":"C1"}"#), .activityMayHaveChanged)
        XCTAssertEqual(classify(#"{"type":"thread_marked"}"#), .activityMayHaveChanged)
        XCTAssertEqual(classify(#"{"type":"message","channel":"D1","user":"U2","text":"hi"}"#), .activityMayHaveChanged)
        XCTAssertEqual(classify(#"{"type":"message","channel":"C9","user":"U2","text":"hey <@U1>"}"#), .activityMayHaveChanged)
        XCTAssertEqual(classify(#"{"type":"message","channel":"C9","user":"U2","text":"ping <!subteam^S1>"}"#), .activityMayHaveChanged)
        XCTAssertEqual(classify(#"{"type":"message","channel":"C9","user":"U2","text":"noise"}"#, watched: ["C9"]), .activityMayHaveChanged)
        XCTAssertEqual(classify(#"{"type":"message","channel":"C9","user":"U2","text":"noise"}"#), .other)
        XCTAssertEqual(classify(#"{"type":"reaction_added","item_user":"U1"}"#), .activityMayHaveChanged)
        XCTAssertEqual(classify(#"{"type":"reaction_added","item_user":"U2"}"#), .other)
        XCTAssertEqual(classify(#"{"type":"presence_change"}"#), .other)
        XCTAssertEqual(classify("not json"), .other)
    }
}
