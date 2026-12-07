import XCTest
@testable import ToolboxKit

final class LinearReviewsTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-07T15:00:00Z")!

    // MARK: - API answer

    /// Trimmed copy of a real answer (names and ids made up).
    private let page = """
    {"data":{"pullRequests":{"pageInfo":{"hasNextPage":true,"endCursor":"cur-1"},"nodes":[
      {"slugId":"aaa","title":"feat: MIG-1 - Serve schemas","number":12,"url":"https://github.com/o/r/pull/12",
       "appUrl":"https://linear.app/acme/review/feat-mig-1-aaa","openedAt":"2026-12-04T18:12:22.000Z",
       "updatedAt":"2026-12-04T22:25:43.103Z","checkStatus":"pending","codeRepository":{"name":"billing-service"},
       "creator":{"id":"u-1","name":"Ada","avatarUrl":"https://example.com/a.png"},"externalCreator":null,
       "viewerReviewState":{"currentDecision":"pending","isReviewRequested":true},"viewerState":null},
      {"slugId":"bot","title":"release: December 7th","number":3,"openedAt":"2026-12-07T12:00:00Z",
       "codeRepository":{"name":"geo-service"},"creator":null,"externalCreator":{"id":"ext-9","name":"gaiia-ci","avatarUrl":null},
       "viewerReviewState":{"currentDecision":"pending","isReviewRequested":true},"viewerState":null},
      {"slugId":"snoozed","title":"fix: snoozed","viewerReviewState":{"currentDecision":"pending","isReviewRequested":true},
       "viewerState":{"snoozedAt":"2026-12-07T14:00:00Z","snoozedUntilAt":null}},
      {"slugId":"woke","title":"fix: snooze ended","viewerReviewState":{"currentDecision":"pending","isReviewRequested":true},
       "viewerState":{"snoozedAt":"2026-12-06T14:00:00Z","snoozedUntilAt":"2026-12-07T09:00:00Z"}},
      {"slugId":"done","title":"fix: approved","viewerReviewState":{"currentDecision":"approved","isReviewRequested":false},"viewerState":null},
      {"slugId":"asked-other","title":"fix: not me","viewerReviewState":{"currentDecision":"pending","isReviewRequested":false},"viewerState":null}
    ]}}}
    """

    func testKeepsOnlyWhatNeedsYourReview() throws {
        guard case let .page(reviews, next) = LinearReviewsAPI.parse(Data(page.utf8), now: now) else {
            return XCTFail("expected a page")
        }
        XCTAssertEqual(reviews.map(\.id), ["aaa", "bot", "woke"])
        XCTAssertEqual(next, "cur-1")
        let first = reviews[0]
        XCTAssertEqual(first.repository, "billing-service")
        XCTAssertEqual(first.number, 12)
        XCTAssertEqual(first.authorName, "Ada")
        XCTAssertEqual(first.authorKey, "u-1")
        XCTAssertEqual(first.checkStatus, "pending")
        XCTAssertEqual(first.appURL?.absoluteString, "https://linear.app/acme/review/feat-mig-1-aaa")
        XCTAssertNotNil(first.openedAt)
        XCTAssertEqual(reviews[1].authorKey, "__externalAuthor__:ext-9")
        XCTAssertEqual(reviews[1].authorName, "gaiia-ci")
    }

    func testLeavesOutPullRequestsTheViewerOpened() throws {
        guard case let .page(reviews, _) = LinearReviewsAPI.parse(Data(page.utf8), viewerId: "u-1", now: now) else {
            return XCTFail("expected a page")
        }
        XCTAssertEqual(reviews.map(\.id), ["bot", "woke"])
    }

    func testAuthErrorsAndJunk() {
        let auth = #"{"errors":[{"message":"Authentication required","extensions":{"type":"authentication error","code":"AUTHENTICATION_ERROR"}}]}"#
        XCTAssertEqual(LinearReviewsAPI.parse(Data(auth.utf8)), .unauthorized)
        let other = #"{"errors":[{"message":"Cannot query field","extensions":{"code":"GRAPHQL_VALIDATION_FAILED"}}]}"#
        XCTAssertEqual(LinearReviewsAPI.parse(Data(other.utf8)), .invalid)
        XCTAssertEqual(LinearReviewsAPI.parse(Data("<html>".utf8)), .invalid)
    }

    func testRequestBodyCarriesTheViewerAndCursor() throws {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: LinearReviewsAPI.body(userId: "u-1", after: "c")) as? [String: Any])
        let variables = try XCTUnwrap(body["variables"] as? [String: String])
        XCTAssertEqual(variables, ["userId": "u-1", "after": "c"])
        XCTAssertTrue((body["query"] as? String)?.contains("reviewerState: {userId: $userId, decision: pending}") == true)
    }

    func testTitleParts() {
        XCTAssertEqual(LinearReview(id: "1", title: "feat: MIG-1 - Do it").titleParts.kind, "feat")
        XCTAssertEqual(LinearReview(id: "1", title: "feat: MIG-1 - Do it").titleParts.text, "MIG-1 - Do it")
        XCTAssertEqual(LinearReview(id: "1", title: "chore(deps): bump").titleParts.kind, "chore(deps)")
        XCTAssertNil(LinearReview(id: "1", title: "Release notes for 3.0").titleParts.kind)
        XCTAssertNil(LinearReview(id: "1", title: "MIG-1: see https://x").titleParts.kind)
    }

    // MARK: - Session and saved filter

    func testSessionFromApplicationStore() throws {
        let store = """
        {"currentUserAccountId":"acct-1","currentUserId":"u-1","userAccounts":{"acct-1":{"id":"acct-1",
         "users":[{"id":"u-1","organization":{"id":"org-1","urlKey":"acme"}}]}},"version":3}
        """
        let session = try XCTUnwrap(LinearSession.parse(applicationStore: store))
        XCTAssertEqual(session, LinearSession(userId: "u-1", userAccountId: "acct-1", urlKey: "acme"))
        XCTAssertNil(LinearSession.parse(applicationStore: "{}"))
        let keys = ["filter_1_/acme/reviews_u-1_me", "filter_2_/acme/reviews_u-1_me", "filter_2_/acme/team/X/all",
                    "filter_2_/other/reviews_u-1_me"]
        XCTAssertEqual(session.reviewsFilterKey(among: keys), "filter_2_/acme/reviews_u-1_me")
        XCTAssertNil(session.reviewsFilterKey(among: ["filter_2_/acme/team/X/all"]))
    }

    func testAuthorIsNotFilterMatchesLinear() throws {
        // Saved by Linear for "Author is not renovate".
        let json = #"{"and":[{"authorFilterValues":{"or":[{"every":{"nin":["__externalAuthor__%3Aext-renovate"]}},{"length":{"eq":0}}]}}]}"#
        let filter = try XCTUnwrap(LinearReviewFilter.parse(json))
        XCTAssertEqual(filter.unsupportedFields, [])
        XCTAssertFalse(filter.matches(LinearReview(id: "r", title: "chore(deps): x", authorKey: "__externalAuthor__:ext-renovate")))
        XCTAssertTrue(filter.matches(LinearReview(id: "a", title: "feat: x", authorKey: "u-1")))
        XCTAssertTrue(filter.matches(LinearReview(id: "n", title: "feat: x", authorKey: nil)))
    }

    func testAuthorIsFilterAndUnknownFields() throws {
        let json = #"{"and":[{"authorFilterValues":{"some":{"in":["u-1"]}}},{"repositoryFilterValues":{"some":{"in":["r"]}}}]}"#
        let filter = try XCTUnwrap(LinearReviewFilter.parse(json))
        XCTAssertEqual(filter.unsupportedFields, ["repositoryFilterValues"])
        XCTAssertTrue(filter.matches(LinearReview(id: "a", title: "x", authorKey: "u-1")))
        XCTAssertFalse(filter.matches(LinearReview(id: "b", title: "x", authorKey: "u-2")))
        XCTAssertFalse(filter.matches(LinearReview(id: "c", title: "x", authorKey: nil)))
        XCTAssertNil(LinearReviewFilter.parse("null"))
    }

    // MARK: - Sync WebSocket

    func testSyncMessagesThatShouldReloadTheList() {
        let me = "u-1"
        XCTAssertEqual(LinearSync.classify(#"{"cmd":"sync","sync":[{"modelName":"PullRequest","data":{"reviewers":["u-1"]}}]}"#, userId: me),
                       .reviewsMayHaveChanged)
        XCTAssertEqual(LinearSync.classify(#"{"cmd":"sync","sync":[{"modelName":"PullRequestUserState","data":{"userId":"u-1"}}]}"#, userId: me),
                       .reviewsMayHaveChanged)
        XCTAssertEqual(LinearSync.classify(#"{"cmd":"sync","sync":[{"modelName":"PullRequest","data":{"reviewers":["u-2"]}}]}"#, userId: me), .other)
        XCTAssertEqual(LinearSync.classify(#"{"cmd":"sync","sync":[{"modelName":"Issue","data":{"assigneeId":"u-1"}}]}"#, userId: me), .other)
        XCTAssertEqual(LinearSync.classify(#"{"cmd":"sync","sync":[],"lastSyncId":1}"#, userId: me), .other)
        XCTAssertEqual(LinearSync.classify(#"{"cmd":"noauth"}"#, userId: me), .notSignedIn)
    }

    func testHandshakeAndURL() throws {
        let session = LinearSession(userId: "u-1", userAccountId: "acct-1", urlKey: "acme")
        XCTAssertEqual(LinearSync.url(for: session)?.absoluteString, "wss://sync.linear.app/?userAccountId=acct-1&userId=u-1")
        let hello = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(LinearSync.handshake(for: session, clientDatabaseId: "db").utf8)) as? [String: Any])
        XCTAssertEqual(hello["cmd"] as? String, "hshk")
        XCTAssertEqual(hello["userId"] as? String, "u-1")
        XCTAssertNil(hello["useBinaryProtocol"], "binary frames are compressed; the tile needs plain JSON")
        XCTAssertNil(hello["compressionDictionaryVersion"])
        XCTAssertEqual(LinearSync.text(fromBinary: Data([0]) + Data("{}".utf8)), "{}")
        XCTAssertNil(LinearSync.text(fromBinary: Data([1, 2, 3])))
    }
}
