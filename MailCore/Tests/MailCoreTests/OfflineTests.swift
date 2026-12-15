import XCTest
import GRDB
@testable import MailCore

/// Offline mode: a draft must survive with no network and across a relaunch,
/// and a send made offline must wait rather than fail.
final class OfflineTests: XCTestCase {

    private func payload(_ body: String = "hello", to: String = "a@b.com") -> DraftPayload {
        DraftPayload(accountId: "acct", to: to, subject: "Subj", body: body,
                     bodyHTML: "<p>\(body)</p>")
    }

    // MARK: - Local drafts

    func testDraftSavedOfflineSurvivesAndReportsUnsynced() async throws {
        let db = try AppDatabase.inMemory()
        try await db.saveLocalDraft(id: "d1", accountId: "acct", payload: payload("on a plane"))

        let stored = try await db.localDraft(id: "d1")
        XCTAssertEqual(stored?.decodedPayload?.body, "on a plane",
                       "the text must be on disk, not only in the composer")
        XCTAssertTrue(stored?.needsPush ?? false, "nothing was pushed to Gmail yet")
        let unsynced = try await db.unsyncedLocalDraftCount()
        XCTAssertEqual(unsynced, 1)
    }

    func testResavingTheSameDraftUpdatesInPlaceAndKeepsGmailIds() async throws {
        let db = try AppDatabase.inMemory()
        try await db.saveLocalDraft(id: "d1", accountId: "acct", payload: payload("first"))
        try await db.markLocalDraftPushed(id: "d1", gmailDraftId: "gd1", draftMessageId: "m1",
                                          contentUpdatedAt: Date().addingTimeInterval(60))
        // A later save (offline, so it carries no ids) must not forget which
        // server-side draft this is, or the next push makes a second copy.
        try await db.saveLocalDraft(id: "d1", accountId: "acct", payload: payload("second"))

        let stored = try await db.localDraft(id: "d1")
        XCTAssertEqual(stored?.decodedPayload?.body, "second")
        XCTAssertEqual(stored?.gmailDraftId, "gd1")
        XCTAssertEqual(stored?.draftMessageId, "m1")
        XCTAssertTrue(stored?.needsPush ?? false, "new content Gmail hasn't seen")
        let all = try await db.allLocalDrafts()
        XCTAssertEqual(all.count, 1, "one draft, not two")
    }

    func testPushIsNotMarkedSyncedWhenTheUserKeptTyping() async throws {
        let db = try AppDatabase.inMemory()
        let buildTime = Date().addingTimeInterval(-30)
        try await db.saveLocalDraft(id: "d1", accountId: "acct", payload: payload("typed more"))
        // The push was built from older content than the row now holds.
        try await db.markLocalDraftPushed(id: "d1", gmailDraftId: "gd1", draftMessageId: "m1",
                                          contentUpdatedAt: buildTime)
        let stored = try await db.localDraft(id: "d1")
        XCTAssertEqual(stored?.gmailDraftId, "gd1", "the ids are still what the next push updates")
        XCTAssertTrue(stored?.needsPush ?? false,
                      "the newer text is still owed to Gmail")
    }

    func testPushQueueHoldsBackADraftTheComposerIsStillTouching() async throws {
        let db = try AppDatabase.inMemory()
        let now = Date()
        try await db.saveLocalDraft(id: "fresh", accountId: "acct", payload: payload(), at: now)
        try await db.saveLocalDraft(id: "stale", accountId: "acct", payload: payload(),
                                    at: now.addingTimeInterval(-600))

        let due = try await db.localDraftsNeedingPush(quietFor: 10, now: now)
        XCTAssertEqual(due.map(\.id), ["stale"],
                       "a draft saved a second ago belongs to a live composer that pushes it itself")
    }

    func testSyncedDraftDropsOutOfThePushQueue() async throws {
        let db = try AppDatabase.inMemory()
        let old = Date().addingTimeInterval(-600)
        try await db.saveLocalDraft(id: "d1", accountId: "acct", payload: payload(), at: old)
        let before = try await db.localDraftsNeedingPush()
        XCTAssertEqual(before.count, 1)
        try await db.markLocalDraftPushed(id: "d1", gmailDraftId: "gd1", draftMessageId: "m1",
                                          contentUpdatedAt: Date())
        let after = try await db.localDraftsNeedingPush()
        XCTAssertEqual(after.count, 0)
        let unsynced = try await db.unsyncedLocalDraftCount()
        XCTAssertEqual(unsynced, 0)
    }

    func testDeletingADraftRemovesIt() async throws {
        let db = try AppDatabase.inMemory()
        try await db.saveLocalDraft(id: "d1", accountId: "acct", payload: payload())
        try await db.deleteLocalDraft(id: "d1")
        let gone = try await db.localDraft(id: "d1")
        XCTAssertNil(gone)
    }

    func testGmailBackedDraftReusesOneRowAcrossReopens() async throws {
        let db = try AppDatabase.inMemory()
        let id = LocalDraft.id(forGmailMessage: "msg-1")
        try await db.saveLocalDraft(id: id, accountId: "acct", payload: payload("edit one"))
        try await db.saveLocalDraft(id: LocalDraft.id(forGmailMessage: "msg-1"),
                                    accountId: "acct", payload: payload("edit two"))
        let all = try await db.allLocalDrafts()
        XCTAssertEqual(all.count, 1,
                       "reopening the same Gmail draft must not fork a second local copy")
        let row = try await db.localDraft(id: id)
        XCTAssertEqual(row?.decodedPayload?.body, "edit two")
    }

    func testEmptyPayloadIsRecognisedSoAnUntouchedReplyIsntSaved() {
        XCTAssertTrue(DraftPayload(accountId: "a", subject: "Re: hi",
                                   quotedText: "> original").isEmpty,
                      "a subject and a quoted trail are what the composer opened with")
        XCTAssertFalse(DraftPayload(accountId: "a", body: "typed").isEmpty)
        XCTAssertFalse(DraftPayload(accountId: "a", to: "x@y.com").isEmpty)
    }

    // MARK: - Failure classification

    func testOfflineAndServerErrorsRetryWhileRefusalsDont() {
        XCTAssertEqual(SendFailure.disposition(for: URLError(.notConnectedToInternet)), .retry)
        XCTAssertEqual(SendFailure.disposition(for: URLError(.timedOut)), .retry)
        XCTAssertEqual(SendFailure.disposition(for: URLError(.networkConnectionLost)), .retry)
        XCTAssertEqual(SendFailure.disposition(for: MailError.http(503, "")), .retry)
        XCTAssertEqual(SendFailure.disposition(for: MailError.http(429, "rate")), .retry,
                       "over quota is a wait, not a refusal")

        XCTAssertEqual(SendFailure.disposition(for: MailError.http(400, "bad address")), .permanent)
        XCTAssertEqual(SendFailure.disposition(for: MailError.http(403, "")), .permanent)
        XCTAssertEqual(SendFailure.disposition(for: MailError.authRevoked("x")), .permanent,
                       "only a fresh sign-in fixes this, so retrying is noise")
        XCTAssertEqual(SendFailure.disposition(for: MailError.noRefreshToken), .permanent)
    }

    func testBackoffGrowsAndIsCapped() {
        XCTAssertEqual(SendFailure.backoff(attempts: 1), 30)
        XCTAssertEqual(SendFailure.backoff(attempts: 2), 60)
        XCTAssertEqual(SendFailure.backoff(attempts: 3), 120)
        XCTAssertEqual(SendFailure.backoff(attempts: 10), 600, "capped")
        XCTAssertEqual(SendFailure.backoff(attempts: 99), 600, "still capped")
        XCTAssertGreaterThan(SendFailure.backoff(attempts: 1), 0)
    }

    // MARK: - Outbox queue state

    private func queue(_ db: AppDatabase, id: String, state: String,
                       attempts: Int = 0, sendAt: Date = Date()) async throws {
        let item = OutboxItem(id: id, accountId: "acct", threadId: nil,
                              toList: "a@b.com", ccList: "", bccList: "",
                              subject: "s", bodyText: "b",
                              sendAt: sendAt, state: state, attempts: attempts)
        try await db.writer.write { db in try item.save(db) }
    }

    func testQueuedSendSurvivesAndIsCountedSeparatelyFromAFailure() async throws {
        let db = try AppDatabase.inMemory()
        try await queue(db, id: "q1", state: "scheduled")
        try await queue(db, id: "q2", state: "sending")
        try await queue(db, id: "f1", state: "failed")

        let summary = try await db.writer.read { db in try OutboxSummary.fetch(db) }
        XCTAssertEqual(summary.queued, 2, "waiting to go out")
        XCTAssertEqual(summary.failed, 1, "gave up, needs the user")
        XCTAssertFalse(summary.isEmpty)
    }

    func testEmptyOutboxSummarisesAsEmpty() async throws {
        let db = try AppDatabase.inMemory()
        let summary = try await db.writer.read { db in try OutboxSummary.fetch(db) }
        XCTAssertEqual(summary, OutboxSummary(queued: 0, failed: 0))
        XCTAssertTrue(summary.isEmpty, "no banner when nothing is waiting")
    }

    func testOutboxItemRoundTripsAttemptsAndLocalDraftLink() async throws {
        let db = try AppDatabase.inMemory()
        let item = OutboxItem(id: "o1", accountId: "acct", threadId: "t1",
                              toList: "a@b.com", ccList: "", bccList: "",
                              subject: "s", bodyText: "b",
                              attachments: [ComposeAttachment(filename: "a.png",
                                                              mimeType: "image/png",
                                                              data: Data([1, 2, 3]))],
                              localDraftId: "d1",
                              sendAt: Date(), attempts: 3)
        try await db.writer.write { db in try item.save(db) }
        let back = try await db.writer.read { db in try OutboxItem.fetchOne(db, key: "o1") }
        XCTAssertEqual(back?.attempts, 3)
        XCTAssertEqual(back?.localDraftId, "d1")
        XCTAssertEqual(back?.attachments.count, 1, "attachments queue offline with the message")
        XCTAssertTrue(back?.isQueued ?? false)
    }

    // MARK: - "Still queued" notification

    /// Collects callbacks from the outbox actor.
    private final class RetryBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [OutboxRetry] = []
        func record(_ r: OutboxRetry) { lock.lock(); items.append(r); lock.unlock() }
        var all: [OutboxRetry] { lock.lock(); defer { lock.unlock() }; return items }
    }

    /// An outbox over `db` whose network monitor is forced online — the
    /// weak-link case, where the path is satisfied and Gmail still can't be
    /// reached. (The monitor is kept alive by the caller's `let`.)
    private func onlineOutbox(_ db: AppDatabase) -> (OutboxManager, NetworkMonitor) {
        let net = NetworkMonitor()
        let outbox = OutboxManager(
            db: db,
            tokens: TokenManager(config: GoogleOAuthConfig(clientID: "x.apps.googleusercontent.com")),
            network: net)
        return (outbox, net)
    }

    private func item(_ db: AppDatabase, id: String) async throws -> OutboxItem {
        try await db.writer.read { db in try OutboxItem.fetchOne(db, key: id) }!
    }

    func testAFailedAttemptThatRetriesSaysTheMessageIsStillQueued() async throws {
        let db = try AppDatabase.inMemory()
        try await queue(db, id: "q1", state: "sending")
        let (outbox, net) = onlineOutbox(db)
        XCTAssertTrue(net.isOnline, "this is the satisfied-but-useless link")
        let box = RetryBox()
        await outbox.setOnSendRetrying { box.record($0) }

        await outbox.recordFailure(try await item(db, id: "q1"), URLError(.timedOut))

        XCTAssertEqual(box.all.count, 1, "the user has to be told it's still waiting")
        let retry = box.all[0]
        XCTAssertEqual(retry.id, "q1")
        XCTAssertEqual(retry.subject, "s")
        XCTAssertEqual(retry.attempts, 1)
        XCTAssertFalse(retry.offline,
                       "the monitor says online — this is the case send() can't catch")
        XCTAssertGreaterThan(retry.nextAttemptAt, Date(), "another attempt is coming")

        let back = try await item(db, id: "q1")
        XCTAssertEqual(back.state, "scheduled", "back in the queue, not failed")
        XCTAssertTrue(back.isQueued)
        let summary = try await db.writer.read { db in try OutboxSummary.fetch(db) }
        XCTAssertEqual(summary.queued, 1)
        XCTAssertEqual(summary.failed, 0, "nothing for the user to fix")
    }

    func testASendTheAppQuitInTheMiddleOfIsNotLeftSendingForever() async throws {
        let db = try AppDatabase.inMemory()
        try await queue(db, id: "stranded", state: "sending")
        try await queue(db, id: "waiting", state: "scheduled")
        let (outbox, _) = onlineOutbox(db)

        await outbox.recoverInterruptedSends()

        let stranded = try await item(db, id: "stranded")
        XCTAssertEqual(stranded.state, "failed", "shown and retryable, not resent blind")
        XCTAssertNotNil(stranded.lastError)
        let waiting = try await item(db, id: "waiting")
        XCTAssertEqual(waiting.state, "scheduled", "an ordinary queued send is untouched")
    }

    func testARefusalGmailWillRepeatDoesNotSayStillQueued() async throws {
        let db = try AppDatabase.inMemory()
        try await queue(db, id: "q1", state: "sending")
        let (outbox, _) = onlineOutbox(db)
        let box = RetryBox()
        await outbox.setOnSendRetrying { box.record($0) }

        await outbox.recordFailure(try await item(db, id: "q1"),
                                   MailError.http(400, "bad address"))

        XCTAssertTrue(box.all.isEmpty,
                      "this one needs the user, and the failed count is where that is said")
        let back = try await item(db, id: "q1")
        XCTAssertEqual(back.state, "failed")
    }

    func testTheLastRetryableAttemptGivesUpWithoutPromisingAnother() async throws {
        let db = try AppDatabase.inMemory()
        try await queue(db, id: "q1", state: "sending",
                        attempts: SendFailure.maxAttempts - 1)
        let (outbox, _) = onlineOutbox(db)
        let box = RetryBox()
        await outbox.setOnSendRetrying { box.record($0) }

        await outbox.recordFailure(try await item(db, id: "q1"), URLError(.timedOut))

        XCTAssertTrue(box.all.isEmpty, "there is no next attempt to wait for")
        let back = try await item(db, id: "q1")
        XCTAssertEqual(back.state, "failed")
    }

    // MARK: - Waking a queue the path monitor can't see

    func testProofTheLinkWorksMakesABackingOffSendDueNow() async throws {
        let db = try AppDatabase.inMemory()
        // Backing off after three attempts against a weak link: eight minutes
        // of nothing, on a connection NWPathMonitor never saw drop.
        try await queue(db, id: "q1", state: "scheduled", attempts: 3,
                        sendAt: Date().addingTimeInterval(240))
        let (outbox, _) = onlineOutbox(db)

        let moved = await outbox.rescheduleWaitingSends()

        XCTAssertEqual(moved, 1)
        let back = try await item(db, id: "q1")
        XCTAssertEqual(back.attempts, 0, "those attempts measured the link, not the message")
        XCTAssertLessThanOrEqual(back.sendAt.timeIntervalSinceNow, 1,
                                 "due now, not in four minutes")
        XCTAssertEqual(back.state, "scheduled")
    }

    func testProofTheLinkWorksLeavesGivenUpAndFutureSendsAlone() async throws {
        let db = try AppDatabase.inMemory()
        // Gave up on its merits: the user retries this one, not the link.
        try await queue(db, id: "f1", state: "failed", attempts: 2)
        // Scheduled by the user for later, never attempted.
        let later = Date().addingTimeInterval(3600)
        try await queue(db, id: "s1", state: "scheduled", attempts: 0, sendAt: later)
        let (outbox, _) = onlineOutbox(db)

        let moved = await outbox.rescheduleWaitingSends()

        XCTAssertEqual(moved, 0, "neither row was waiting on the network")
        let failed = try await item(db, id: "f1")
        XCTAssertEqual(failed.state, "failed")
        let scheduled = try await item(db, id: "s1")
        XCTAssertEqual(scheduled.sendAt.timeIntervalSince1970,
                       later.timeIntervalSince1970, accuracy: 0.001,
                       "send later still means later")
    }

    // MARK: - Unsent mail in the Drafts mailbox

    private func gmailDraftThread(_ db: AppDatabase, id: String, at date: Date) async throws {
        try await db.writer.write { db in
            try MailThread(accountId: "acct", id: id, subject: "from gmail", snippet: "",
                           lastDate: date, isUnread: false, isStarred: false,
                           participants: "them@example.com", messageCount: 1,
                           category: "other", hasDraft: true, hasAttachments: false).insert(db)
            try db.execute(sql: """
                INSERT INTO thread_label (accountId, threadId, labelId) VALUES (?, ?, ?)
                """, arguments: ["acct", id, GmailLabels.draft])
        }
    }

    func testDraftsShowsGmailDraftsQueuedSendsAndDeviceOnlyDrafts() async throws {
        let db = try AppDatabase.inMemory()
        try await db.writer.write { db in try Account(id: "acct", email: "me@example.com").insert(db) }
        let now = Date()
        try await gmailDraftThread(db, id: "t1", at: now.addingTimeInterval(-300))
        try await queue(db, id: "q1", state: "scheduled", sendAt: now.addingTimeInterval(-60))
        try await queue(db, id: "f1", state: "failed", sendAt: now.addingTimeInterval(-120))
        try await db.saveLocalDraft(id: "d1", accountId: "acct",
                                    payload: payload("on a train", to: "her@example.com"),
                                    at: now.addingTimeInterval(-30))

        let rows = try await db.writer.read { db in try MailboxFilter.drafts.fetch(db) }

        XCTAssertEqual(rows.map(\.id),
                       ["pending:localDraft:d1", "pending:queued:q1", "pending:failed:f1", "t1"],
                       "everything unsent, most recently touched first")
        XCTAssertEqual(rows.map(\.pendingKind),
                       [.localDraft, .queued, .failed, nil],
                       "and each marked for what it is")
        XCTAssertEqual(rows[0].pendingSourceId, "d1")
        XCTAssertEqual(rows[1].pendingSourceId, "q1", "the row knows which outbox item it is")
        XCTAssertEqual(rows[0].participants, "her@example.com")
        XCTAssertEqual(rows[0].snippet, "on a train", "the text he went looking for")
        XCTAssertTrue(rows.allSatisfy(\.hasDraft), "none of these has been sent")
    }

    func testDraftsDoesNotShowTheSameMessageTwice() async throws {
        let db = try AppDatabase.inMemory()
        // Gmail has a copy of this one: it is already a row by its label.
        try await db.saveLocalDraft(id: "d1", accountId: "acct", payload: payload("pushed"))
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE local_draft SET draftMessageId = 'm1' WHERE id = 'd1'")
        }
        // And this one has been handed to the outbox, which has its own row.
        try await db.saveLocalDraft(id: "d2", accountId: "acct", payload: payload("queued"))
        let item = OutboxItem(id: "q1", accountId: "acct", threadId: nil,
                              toList: "a@b.com", ccList: "", bccList: "",
                              subject: "s", bodyText: "queued", localDraftId: "d2",
                              sendAt: Date())
        try await db.writer.write { db in try item.save(db) }

        let rows = try await db.writer.read { db in try MailThread.pendingDrafts(db) }

        XCTAssertEqual(rows.map(\.id), ["pending:queued:q1"],
                       "one row per message, not three")
    }

    func testAnEmptyDeviceDraftIsNotAnUnsentMessage() async throws {
        let db = try AppDatabase.inMemory()
        try await db.saveLocalDraft(id: "d1", accountId: "acct",
                                    payload: DraftPayload(accountId: "acct", subject: "Re: hi"))

        let rows = try await db.writer.read { db in try MailThread.pendingDrafts(db) }

        XCTAssertTrue(rows.isEmpty, "an untouched reply isn't something he wrote")
    }

    func testWithdrawHandsAQueuedSendBackAndEmptiesTheQueue() async throws {
        let db = try AppDatabase.inMemory()
        try await queue(db, id: "q1", state: "failed")
        let (outbox, _) = onlineOutbox(db)

        let item = await outbox.withdraw(id: "q1")

        XCTAssertEqual(item?.id, "q1")
        XCTAssertEqual(item?.bodyText, "b", "the content comes back for the composer")
        let summary = try await db.writer.read { db in try OutboxSummary.fetch(db) }
        XCTAssertTrue(summary.isEmpty, "it is a draft now, not a send")
    }

    func testWithdrawLeavesASendThatIsAlreadyGoingOut() async throws {
        let db = try AppDatabase.inMemory()
        try await queue(db, id: "q1", state: "sending")
        let (outbox, _) = onlineOutbox(db)

        let item = await outbox.withdraw(id: "q1")

        XCTAssertNil(item, "it may well land; withdrawing it is how a queue loses mail")
        let back = try await self.item(db, id: "q1")
        XCTAssertEqual(back.state, "sending")
    }

    func testMigrationAddsOfflineColumnsToAnExistingDatabase() throws {
        // v19 rows predate the offline work: the new columns must arrive with
        // defaults rather than needing a wipe.
        let queue = try DatabaseQueue()
        _ = try AppDatabase(queue)
        try queue.read { db in
            XCTAssertTrue(try db.tableExists("local_draft"))
            let columns = try db.columns(in: "outbox").map(\.name)
            XCTAssertTrue(columns.contains("attempts"))
            XCTAssertTrue(columns.contains("localDraftId"))
        }
    }
}

/// Being the system's default mail app means every mailto: link on the
/// device arrives in the composer, written by whoever authored it.
final class MailtoLinkTests: XCTestCase {

    private func parse(_ s: String) -> MailtoLink? {
        guard let url = URL(string: s) else { return nil }
        return MailtoLink.parse(url)
    }

    func testPlainRecipient() {
        XCTAssertEqual(parse("mailto:jo@x.com"), MailtoLink(to: "jo@x.com"))
    }

    func testBlankLinkOpensAnEmptyMessage() {
        XCTAssertEqual(parse("mailto:"), MailtoLink())
    }

    func testSubjectCcBccAndBody() {
        let link = parse("mailto:jo@x.com?subject=Hi%20there&cc=a@b.com&bcc=c@d.com&body=Line%20one")
        XCTAssertEqual(link?.to, "jo@x.com")
        XCTAssertEqual(link?.subject, "Hi there")
        XCTAssertEqual(link?.cc, "a@b.com")
        XCTAssertEqual(link?.bcc, "c@d.com")
        XCTAssertEqual(link?.body, "Line one", "the body used to be dropped")
    }

    func testRecipientsInTheQueryJoinThoseInThePath() {
        XCTAssertEqual(parse("mailto:a@b.com?to=c@d.com")?.to, "a@b.com, c@d.com")
        XCTAssertEqual(parse("mailto:?to=c@d.com")?.to, "c@d.com",
                       "a link with no path at all is legal")
    }

    func testMultipleRecipientsAndRepeatedHeaders() {
        XCTAssertEqual(parse("mailto:a@b.com,c@d.com")?.to, "a@b.com, c@d.com")
        XCTAssertEqual(parse("mailto:a@b.com?cc=x@y.com&cc=z@y.com")?.cc, "x@y.com, z@y.com",
                       "repeats are additive, not last-one-wins")
    }

    func testHeaderNamesAreCaseInsensitive() {
        let link = parse("mailto:a@b.com?SUBJECT=Shout&Cc=x@y.com")
        XCTAssertEqual(link?.subject, "Shout")
        XCTAssertEqual(link?.cc, "x@y.com")
    }

    func testTrailingAndEmptyFieldsAreTidiedAway() {
        XCTAssertEqual(parse("mailto:a@b.com,")?.to, "a@b.com")
        XCTAssertEqual(parse("mailto:a@b.com?cc=&subject=S")?.cc, "")
    }

    func testQuotedDisplayNameWithACommaSurvives() {
        XCTAssertEqual(parse("mailto:%22Doe,%20John%22%20%3Cj@x.com%3E")?.to,
                       "\"Doe, John\" <j@x.com>",
                       "the comma is part of the name, not a second recipient")
    }

    func testNonMailtoURLIsRejected() {
        XCTAssertNil(parse("https://example.com"))
        XCTAssertNil(parse("spoon://thread/1"))
    }
}
