import XCTest
import GRDB
@testable import MailCore

/// One reply, one draft in Gmail — however slow the upload and whoever else
/// asks for the same push meanwhile.
@MainActor
final class DraftPusherTests: XCTestCase {

    private actor FakeGmail: DraftRemote {
        var drafts: [String: (messageId: String, marker: String)] = [:]
        private var n = 0
        private var dropNextAnswer = false
        private let delay: UInt64
        init(delay: UInt64 = 0) { self.delay = delay }
        func loseNextAnswer() { dropNextAnswer = true }

        private func marker(_ raw: Data) -> String {
            String(decoding: raw, as: UTF8.self).components(separatedBy: "\r\n")
                .first { $0.hasPrefix("X-Spoon-Draft: ") }.map { String($0.dropFirst(15)) } ?? ""
        }
        func createDraft(raw: Data, threadId: String?) async throws -> (draftId: String, messageId: String) {
            try await Task.sleep(nanoseconds: delay)
            n += 1
            drafts["d\(n)"] = ("m\(n)", marker(raw))
            if dropNextAnswer { dropNextAnswer = false; throw URLError(.networkConnectionLost) }
            return ("d\(n)", "m\(n)")
        }
        func updateDraft(draftId: String, raw: Data, threadId: String?) async throws -> (draftId: String, messageId: String)? {
            guard drafts[draftId] != nil else { return nil }
            n += 1
            drafts[draftId] = ("m\(n)", marker(raw))
            return (draftId, "m\(n)")
        }
        func updateDraft(messageId: String, raw: Data, threadId: String?) async throws -> (draftId: String, messageId: String)? {
            guard let id = drafts.first(where: { $0.value.messageId == messageId })?.key else { return nil }
            return try await updateDraft(draftId: id, raw: raw, threadId: threadId)
        }
        func findDraft(marker: String, threadId: String?) async throws -> (draftId: String, messageId: String)? {
            drafts.first { $0.value.marker == marker }.map { ($0.key, $0.value.messageId) }
        }
        func deleteDraft(messageId: String) async throws {
            drafts = drafts.filter { $0.value.messageId != messageId }
        }
    }

    private func setUp(_ gmail: FakeGmail) throws -> (AppDatabase, DraftPusher, UserDefaults) {
        let db = try AppDatabase.inMemory()
        let defaults = UserDefaults(suiteName: "DraftPusherTests-" + UUID().uuidString)!
        return (db, DraftPusher(db: db, remote: { _ in gmail }, fromEmail: { _ in "me@x.com" },
                                defaults: defaults), defaults)
    }

    private func reply(_ body: String) -> DraftPayload {
        DraftPayload(accountId: "acct", to: "a@b.com", body: body, threadId: "t1", inReplyTo: "<q@b.com>")
    }

    func testASlowUploadIsNotStartedTwice() async throws {
        let gmail = FakeGmail(delay: 200_000_000)
        let (db, pusher, _) = try setUp(gmail)
        try await db.saveLocalDraft(id: "r", accountId: "acct", payload: reply("one"))
        async let composer = pusher.push(id: "r")
        async let flush = pusher.push(id: "r")
        try await Task.sleep(nanoseconds: 50_000_000)
        try await db.saveLocalDraft(id: "r", accountId: "acct", payload: reply("one two"))
        async let reopened = pusher.push(id: "r")
        _ = try await (composer, flush, reopened)
        let count = await gmail.drafts.count
        XCTAssertEqual(count, 1)
        let row = try await db.localDraft(id: "r")
        XCTAssertFalse(row?.needsPush ?? true, "what was typed during the upload went up too")
    }

    func testALostAnswerFindsTheDraftInsteadOfMakingAnother() async throws {
        let gmail = FakeGmail()
        let (db, pusher, defaults) = try setUp(gmail)
        try await db.saveLocalDraft(id: "r", accountId: "acct", payload: reply("one"))
        await gmail.loseNextAnswer()
        do { _ = try await pusher.push(id: "r"); XCTFail("the answer was lost") } catch {}
        // A relaunch: nothing in memory survives.
        let relaunched = DraftPusher(db: db, remote: { _ in gmail }, fromEmail: { _ in "me@x.com" },
                                     defaults: defaults)
        _ = try await relaunched.push(id: "r")
        let count = await gmail.drafts.count
        XCTAssertEqual(count, 1)
    }

    func testADraftSentDuringItsUploadLeavesNothingBehind() async throws {
        let gmail = FakeGmail(delay: 200_000_000)
        let (db, pusher, _) = try setUp(gmail)
        try await db.saveLocalDraft(id: "r", accountId: "acct", payload: reply("one"))
        async let push = pusher.push(id: "r")
        try await Task.sleep(nanoseconds: 50_000_000)
        try await db.deleteLocalDraft(id: "r")
        _ = try await push
        let count = await gmail.drafts.count
        XCTAssertEqual(count, 0)
    }

    func testAReplacedVersionStillOpensTheSameDraft() async throws {
        let gmail = FakeGmail()
        let (db, pusher, _) = try setUp(gmail)
        try await db.saveLocalDraft(id: "r", accountId: "acct", payload: reply("one"))
        let first = try await pusher.push(id: "r")
        try await db.saveLocalDraft(id: "r", accountId: "acct", payload: reply("two"))
        _ = try await pusher.push(id: "r")
        let row = await pusher.localDraft(accountId: "acct", messageId: first!.messageId)
        XCTAssertEqual(row?.id, "r")
    }

    func testReplyingAgainFindsTheUnfinishedReply() async throws {
        let db = try AppDatabase.inMemory()
        try await db.saveLocalDraft(id: "r", accountId: "acct", payload: reply("one"))
        let same = try await db.unfinishedReply(accountId: "acct", threadId: "t1", inReplyTo: "<q@b.com>")
        XCTAssertEqual(same?.id, "r")
        let newerMessage = try await db.unfinishedReply(accountId: "acct", threadId: "t1", inReplyTo: "<q2@b.com>")
        XCTAssertNil(newerMessage)
        // Pushed long ago and no longer in the thread: sent or deleted elsewhere.
        try await db.markLocalDraftPushed(id: "r", gmailDraftId: "d", draftMessageId: "m",
                                          contentUpdatedAt: Date(), at: Date().addingTimeInterval(-600))
        let gone = try await db.unfinishedReply(accountId: "acct", threadId: "t1", inReplyTo: "<q@b.com>")
        XCTAssertNil(gone)
    }
}
