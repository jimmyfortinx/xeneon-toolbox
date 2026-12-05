import XCTest
@testable import ToolboxKit

final class MailInboxTests: XCTestCase {
    private func account(_ email: String, server: String = "", messages: [MailSnapshot.Message] = []) -> MailSnapshot.Account {
        MailSnapshot.Account(name: "Google", email: email, server: server, unread: messages.count, messages: messages)
    }

    func testDecodesScriptOutput() {
        let json = """
        {"accounts":[{"name":"Google","email":"me@gmail.com","server":"imap.gmail.com","unread":3,
        "messages":[{"id":"abc@mail.gmail.com","sender":"Jane <jane@x.com>","subject":"Hi","received":1700000000,"read":true}]}]}
        """
        let snapshot = MailInbox.decode(json)
        XCTAssertEqual(snapshot?.accounts.first?.unread, 3)
        XCTAssertEqual(snapshot?.accounts.first?.messages.first?.subject, "Hi")
        XCTAssertEqual(snapshot?.accounts.first?.messages.first?.read, true)
        XCTAssertNil(MailInbox.decode("not json"))
    }

    func testRowsMergeAccountsNewestFirst() {
        let snapshot = MailSnapshot(accounts: [
            account("me@gmail.com", messages: [.init(id: "a", sender: "A", subject: "old", received: 100)]),
            account("me@work.com", messages: [.init(id: "b", sender: "B", subject: "new", received: 200, read: true),
                                              .init(id: "c", sender: "C", subject: "", received: 50)]),
        ])
        let rows = MailInbox.rows(snapshot)
        XCTAssertEqual(rows.map(\.messageID), ["b", "a", "c"])
        XCTAssertEqual(rows.map(\.accountIndex), [1, 0, 1])
        XCTAssertEqual(rows.map(\.unread), [false, true, true])
        XCTAssertEqual(rows.last?.subject, "(No subject)")
    }

    func testUnreadTotalSumsAccounts() {
        let snapshot = MailSnapshot(accounts: [
            MailSnapshot.Account(name: "A", email: "", server: "", unread: 4, messages: []),
            MailSnapshot.Account(name: "B", email: "", server: "", unread: 2, messages: []),
        ])
        XCTAssertEqual(snapshot.unreadTotal, 6)
    }

    func testDisplayName() {
        XCTAssertEqual(MailInbox.displayName("Jane Doe <jane@x.com>"), "Jane Doe")
        XCTAssertEqual(MailInbox.displayName("\"Doe, Jane\" <jane@x.com>"), "Doe, Jane")
        XCTAssertEqual(MailInbox.displayName("<jane@x.com>"), "jane@x.com")
        XCTAssertEqual(MailInbox.displayName("jane@x.com"), "jane@x.com")
    }

    func testGoogleAccountLinksToGmailSearch() {
        let url = MailInbox.link(messageID: "<CA+x/y=z@mail.gmail.com>",
                                 account: account("me@company.com", server: "imap.gmail.com"))
        XCTAssertEqual(url?.absoluteString,
                       "https://mail.google.com/mail/?authuser=me%40company.com#search/rfc822msgid%3ACA%2Bx%2Fy%3Dz%40mail.gmail.com")
    }

    func testGmailAddressIsGoogleWithoutServer() {
        let url = MailInbox.link(messageID: "id@x", account: account("me@gmail.com"))
        XCTAssertEqual(url?.host, "mail.google.com")
    }

    func testOtherAccountsOpenInMail() {
        let url = MailInbox.link(messageID: "id@x.com", account: account("me@icloud.com", server: "imap.mail.me.com"))
        XCTAssertEqual(url?.absoluteString, "message://%3Cid%40x.com%3E")
        XCTAssertNil(MailInbox.link(messageID: "", account: account("me@icloud.com")))
    }

    func testFailureClassification() {
        XCTAssertEqual(MailInbox.failure(fromStderr: "execution error: Not authorized to send Apple events to Mail. (-1743)"),
                       .notAuthorized)
        XCTAssertEqual(MailInbox.failure(fromStderr: "boom\nmore"), .other("boom"))
        XCTAssertEqual(MailInbox.failure(fromStderr: ""), .other("Could not read Apple Mail"))
    }
}
