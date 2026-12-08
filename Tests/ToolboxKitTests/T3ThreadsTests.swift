import XCTest
@testable import ToolboxKit

final class T3ThreadsTests: XCTestCase {
    private let now = T3ThreadFeed.date("2026-12-04T14:00:00Z")!

    /// A finished, already-read top-level thread; tests override what they need.
    /// `extra` is a list of `,"key":value` overrides merged over the defaults.
    private func thread(_ id: String, _ extra: String = "") -> String {
        let base = """
        {"id":"\(id)","projectId":"p1","title":"Thread \(id)","status":"completed",
         "latestRunId":"run:\(id):1","activeRunId":null,
         "latestRunCompletedAt":"2026-12-04T12:00:00.000Z","lastVisitedAt":"2026-12-04T12:30:00.000Z",
         "pendingRuntimeRequest":null,"interactionMode":"default","hasActionableProposedPlan":false,
         "settledOverride":null,"archivedAt":null,"deletedAt":null,"updatedAt":"2026-12-04T12:00:00.000Z",
         "lineage":{"parentThreadId":null,"relationshipToParent":null,"rootThreadId":"\(id)"}}
        """
        var object = try! JSONSerialization.jsonObject(with: Data(base.utf8)) as! [String: Any]
        if !extra.isEmpty {
            let overrides = try! JSONSerialization.jsonObject(with: Data("{\(extra.dropFirst())}".utf8)) as! [String: Any]
            object.merge(overrides) { _, new in new }
        }
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func state(_ threads: [String]) throws -> T3ShellState {
        let json = """
        {"_tag":"Chunk","requestId":"1","values":[{"kind":"snapshot","snapshot":{"schemaVersion":2,"snapshotSequence":1,
         "threads":[\(threads.joined(separator: ","))],"archivedThreads":[],
         "projects":[{"id":"p1","title":"xeneon-toolbox"}]}}]}
        """
        var s = T3ShellState()
        for m in try T3RPC.decode(json) { for v in m.values ?? [] { s.apply(v) } }
        return s
    }

    private func rows(_ threads: [String]) throws -> [T3ThreadRow] {
        T3ThreadFeed.rows(try state(threads), environmentId: "env", environmentLabel: "Mac", now: now)
    }

    func testReadCompletedThreadHasNoBadge() throws {
        let r = try rows([thread("a")])
        XCTAssertEqual(r.count, 1)
        XCTAssertNil(r[0].badge)
        XCTAssertEqual(r[0].project, "xeneon-toolbox")
    }

    func testUnreadCompletedThreadIsCompleted() throws {
        let r = try rows([thread("a", #","lastVisitedAt":"2026-12-04T11:00:00.000Z""#)])
        XCTAssertEqual(r.first?.badge, .completed)
    }

    func testPendingRequestsMapToInputAndApproval() throws {
        let r = try rows([
            thread("in", #","status":"waiting","activityRunStatus":"waiting","pendingRuntimeRequest":{"kind":"user_input"}"#),
            thread("ap", #","status":"waiting","pendingRuntimeRequest":{"kind":"command_approval"}"#),
        ])
        let byId = Dictionary(uniqueKeysWithValues: r.map { ($0.threadId, $0.badge) })
        XCTAssertEqual(byId["in"], .input)
        XCTAssertEqual(byId["ap"], .approval)
    }

    func testWorkingSettledSnoozedArchivedSubagentAndIdleAreHidden() throws {
        let r = try rows([
            thread("working", #","status":"running","activityRunStatus":"running""#),
            thread("settled", #","settledOverride":"settled""#),
            thread("snoozed", #","snoozedUntil":"2026-12-04T15:00:00.000Z""#),
            thread("archived", #","archivedAt":"2026-12-04T13:00:00.000Z""#),
            thread("idle", #","latestRunId":null"#),
            thread("sub", #","lineage":{"parentThreadId":"x","relationshipToParent":"subagent","rootThreadId":"x"}"#),
            thread("bg", #","pendingBackgroundTasks":[{"kind":"command","awaited":true}]"#),
        ])
        XCTAssertEqual(r.map(\.threadId), [])
    }

    func testExpiredSnoozeShowsAgain() throws {
        let r = try rows([thread("a", #","snoozedUntil":"2026-12-04T13:00:00.000Z""#)])
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r.first?.badge, .woke)
    }

    func testWokeClearsOnceVisitedAfterWaking() throws {
        let r = try rows([thread("a", #","snoozedUntil":"2026-12-04T13:00:00.000Z","lastVisitedAt":"2026-12-04T13:30:00.000Z""#)])
        XCTAssertEqual(r.count, 1)
        XCTAssertNil(r.first?.badge)
    }

    func testRequestOutranksWoke() throws {
        let r = try rows([thread("a", #","snoozedUntil":"2026-12-04T13:00:00.000Z","status":"waiting","pendingRuntimeRequest":{"kind":"command_approval"}"#)])
        XCTAssertEqual(r.first?.badge, .approval)
    }

    func testFailedOnlyWhileUnread() throws {
        let unread = try rows([thread("f", #","status":"failed","lastVisitedAt":"2026-12-04T11:00:00.000Z""#)])
        XCTAssertEqual(unread.first?.badge, .failed)
        let read = try rows([thread("f", #","status":"failed""#)])
        XCTAssertNil(read.first?.badge)
    }

    func testPlanReady() throws {
        let r = try rows([thread("p", #","interactionMode":"plan","hasActionableProposedPlan":true"#)])
        XCTAssertEqual(r.first?.badge, .plan)
    }

    func testSubagentRequestMarksParent() throws {
        let r = try rows([
            thread("parent"),
            thread("child", #","status":"waiting","pendingRuntimeRequest":{"kind":"user_input"},"lineage":{"parentThreadId":"parent","relationshipToParent":"subagent","rootThreadId":"parent"}"#),
        ])
        XCTAssertEqual(r.map(\.threadId), ["parent"])
        XCTAssertEqual(r.first?.badge, .input)
    }

    func testNewestFirstAndPullRequest() throws {
        let r = try rows([
            thread("old"),
            thread("new", #","updatedAt":"2026-12-04T13:00:00.000Z","pullRequests":[{"number":31,"snapshot":{"state":"merged"}},{"number":79,"snapshot":{"state":"open"}}]"#),
        ])
        XCTAssertEqual(r.map(\.threadId), ["new", "old"])
        XCTAssertEqual(r.first?.pullRequestNumber, 79)
        XCTAssertEqual(r.first?.pullRequestOpen, true)
    }

    func testDeltasUpdateAndRemove() throws {
        var s = try state([thread("a"), thread("b")])
        let updated = try T3RPC.decode("""
        [{"_tag":"Chunk","requestId":"1","values":[
          {"kind":"thread.updated","sequence":2,"location":"active","thread":\(thread("a", #","title":"Renamed""#))},
          {"kind":"thread.removed","sequence":3,"location":"active","threadId":"b"},
          {"kind":"synchronized"}]},{"_tag":"Pong"}]
        """)
        XCTAssertEqual(updated.count, 2)
        for m in updated { for v in m.values ?? [] { s.apply(v) } }
        XCTAssertEqual(s.threads.keys.sorted(), ["a"])
        XCTAssertEqual(s.threads["a"]?.title, "Renamed")
        let archived = try T3RPC.decode("""
        {"_tag":"Chunk","requestId":"1","values":[{"kind":"thread.updated","sequence":4,"location":"archive","thread":\(thread("a"))}]}
        """)
        for v in archived[0].values ?? [] { s.apply(v) }
        XCTAssertTrue(s.threads.isEmpty)
    }

    func testSnapshotRequiredAsksToResubscribe() throws {
        var s = T3ShellState()
        let m = try T3RPC.decode(#"{"_tag":"Chunk","requestId":"1","values":[{"kind":"snapshot-required"}]}"#)
        XCTAssertEqual(s.apply(m[0].values![0]), .resubscribe)
    }

    func testFrameAssembler() {
        var a = T3FrameAssembler()
        XCTAssertNil(a.feed("\u{1E}{\"_tag\":"))
        XCTAssertEqual(a.feed("\"Pong\"}"), #"{"_tag":"Pong"}"#)
        XCTAssertEqual(a.feed("{}"), "{}")
    }

    func testLinkEncodesIds() {
        let row = T3ThreadRow(environmentId: "env-1", environmentLabel: "Mac", threadId: "thread:subagent:abc",
                              title: "t", project: "p", badge: nil, updatedAt: nil, pullRequestNumber: nil,
                              pullRequestOpen: false)
        XCTAssertEqual(row.link?.absoluteString, "t3code://threads/env-1/thread:subagent:abc")
    }
}
