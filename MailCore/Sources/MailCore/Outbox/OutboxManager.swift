import Foundation
import GRDB

/// Holds scheduled/undoable/queued sends and delivers them when due.
///
/// The queue has always been local and durable (the `outbox` table survives a
/// relaunch), but it treated an absent network as a failure: a send made
/// offline was attempted immediately, marked `failed`, and then re-attempted
/// every sixty seconds forever — the same treatment as a message Gmail had
/// refused on its merits. Now the pump sits still while the link is down, the
/// link coming back wakes it, each retry backs off, and a refusal Gmail will
/// repeat is recorded as failed and left alone for the user.
public actor OutboxManager {
    private let db: AppDatabase
    private let tokens: TokenManager
    private let network: NetworkMonitor
    private var accountEmails: [String: String] = [:]
    private var loopTask: Task<Void, Never>?
    private var networkObserver: UUID?

    /// Called with (accountId, threadId) once a message is actually delivered,
    /// so the app can pull that thread in immediately.
    private var onSent: (@Sendable (String, String) -> Void)?

    /// Called whenever the queue's shape changes, so the UI can say how many
    /// sends are waiting and whether any gave up.
    private var onQueueChanged: (@Sendable (OutboxSummary) -> Void)?

    /// Called when an attempt failed and the item went back to waiting, so
    /// the UI can say the message is still queued rather than leave the user
    /// with an undo toast that implied it went.
    ///
    /// Only the retrying case: a send that gave up for good shows up in the
    /// summary's `failed` count, which already has somewhere to be said.
    private var onSendRetrying: (@Sendable (OutboxRetry) -> Void)?

    public init(db: AppDatabase, tokens: TokenManager,
                network: NetworkMonitor = .shared) {
        self.db = db
        self.tokens = tokens
        self.network = network
    }

    public func setOnSent(_ handler: @Sendable @escaping (String, String) -> Void) {
        onSent = handler
    }

    public func setOnQueueChanged(_ handler: @Sendable @escaping (OutboxSummary) -> Void) {
        onQueueChanged = handler
    }

    public func setOnSendRetrying(_ handler: @Sendable @escaping (OutboxRetry) -> Void) {
        onSendRetrying = handler
    }

    public func updateAccountEmails(_ emails: [String: String]) {
        accountEmails = emails
    }

    public func start() {
        guard loopTask == nil else { return }
        // The link returning is the moment a queued send should go, not up to
        // three seconds later — and, more to the point, it's what clears the
        // attempt counter so an overnight queue doesn't sit through a
        // backoff it earned while there was no network to use.
        networkObserver = network.observe { [weak self] online in
            guard online else { return }
            Task { await self?.networkReturned() }
        }
        loopTask = Task {
            await recoverInterruptedSends()
            while !Task.isCancelled {
                await pump()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    /// A row still `sending` at launch was mid-request when the app last
    /// quit. `pump` only picks up `scheduled` rows, so it sat there for good,
    /// counted as "waiting to send" and never tried again. Whether Gmail took
    /// it before the quit can't be known from here, so it isn't resent on its
    /// own: it becomes a failed send, where it is shown and can be retried or
    /// taken back.
    func recoverInterruptedSends() async {
        _ = try? await db.writer.write { db in
            try db.execute(sql: """
                UPDATE outbox SET state = 'failed', lastError = ? WHERE state = 'sending'
                """, arguments: ["Interrupted: the app quit while this was sending. "
                                 + "Check Sent before retrying, it may have gone."])
        }
        await publishSummary()
    }

    public func stop() {
        loopTask?.cancel()
        loopTask = nil
        if let token = networkObserver { network.removeObserver(token) }
        networkObserver = nil
    }

    public func schedule(_ item: OutboxItem) async throws {
        try await db.writer.write { db in
            try item.save(db)
        }
        await publishSummary()
    }

    /// Cancels a scheduled send (undo). Returns true if it was still pending.
    @discardableResult
    public func cancel(id: String) async -> Bool {
        let cancelled = (try? await db.writer.write { db in
            try db.execute(sql: "DELETE FROM outbox WHERE id = ? AND state = 'scheduled'",
                           arguments: [id])
            return db.changesCount > 0
        }) ?? false
        if cancelled { await publishSummary() }
        return cancelled
    }

    /// The link came back: everything that was only waiting on a network is
    /// due now. Attempt counts reset, because those attempts measured the
    /// outage, not the message.
    private func networkReturned() async {
        await rescheduleWaitingSends()
        await pump()
    }

    /// Something else just reached Gmail over this link, so a send backing
    /// off against it has no reason to sit out the rest of that backoff.
    ///
    /// `NWPathMonitor` calls a weak-but-present connection satisfied, so
    /// weak-to-good is not a transition and `networkReturned` never fires for
    /// it — the case `SendFailure.backoff` notes and couldn't handle. A
    /// completed sync is the proof the monitor can't give: the poll runs
    /// every twenty seconds, so this turns a ten-minute cap into a
    /// twenty-second wait without softening the backoff for a send that is
    /// genuinely broken (a refusal is `failed`, which this leaves alone).
    public func linkProvenWorking() async {
        await rescheduleWaitingSends()
        await pump()
    }

    /// Makes every send that is only waiting on the network due now, and
    /// forgets the attempts it spent waiting. Rows that gave up (`failed`)
    /// are the user's to retry and are untouched.
    ///
    /// Returns how many rows moved, which is also how a test sees this
    /// without a Gmail round trip.
    @discardableResult
    func rescheduleWaitingSends() async -> Int {
        (try? await db.writer.write { db in
            try db.execute(sql: """
                UPDATE outbox SET sendAt = ?, attempts = 0
                WHERE state = 'scheduled' AND attempts > 0
                """, arguments: [Date()])
            return db.changesCount
        }) ?? 0
    }

    /// Takes a waiting or given-up send out of the queue and hands it back,
    /// so the app can reopen it in the composer.
    ///
    /// This is the way out of the outbox for a message the user went looking
    /// for in Drafts and found queued: `cancel` only covers the undo window,
    /// and a send backing off against a weak link is past it. A send already
    /// in flight is left alone — it may well land, and withdrawing it would
    /// be the one way this queue could lose a message.
    public func withdraw(id: String) async -> OutboxItem? {
        let item = try? await db.writer.write { db -> OutboxItem? in
            guard let item = try OutboxItem.fetchOne(db, key: id),
                  item.state == "scheduled" || item.state == "failed" else { return nil }
            try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [id])
            return item
        }
        if item != nil { await publishSummary() }
        return item ?? nil
    }

    /// Puts a given-up send back in the queue — the user asking again, or the
    /// app deciding a changed condition (a fresh sign-in) deserves one.
    public func retry(id: String) async {
        _ = try? await db.writer.write { db in
            try db.execute(sql: """
                UPDATE outbox SET state = 'scheduled', sendAt = ?, attempts = 0, lastError = NULL
                WHERE id = ? AND state = 'failed'
                """, arguments: [Date(), id])
        }
        await pump()
    }

    public func retryAllFailed() async {
        _ = try? await db.writer.write { db in
            try db.execute(sql: """
                UPDATE outbox SET state = 'scheduled', sendAt = ?, attempts = 0, lastError = NULL
                WHERE state = 'failed'
                """, arguments: [Date()])
        }
        await pump()
    }

    public func summary() async -> OutboxSummary {
        (try? await db.writer.read { db in try OutboxSummary.fetch(db) }) ?? OutboxSummary()
    }

    private func publishSummary() async {
        guard let onQueueChanged else { return }
        onQueueChanged(await summary())
    }

    public func pump() async {
        // Nothing to attempt against a link that isn't there. The rows stay
        // `scheduled`, which is what the UI reads as "queued" — no attempt is
        // spent, no token refresh is tried, no spurious failure is shown.
        guard network.isOnline else { return }

        let due: [OutboxItem] = (try? await db.writer.read { db in
            try OutboxItem
                .filter(sql: "state = 'scheduled' AND sendAt <= ?", arguments: [Date()])
                .fetchAll(db)
        }) ?? []
        guard !due.isEmpty else { return }

        for item in due {
            _ = try? await db.writer.write { db in
                try db.execute(sql: "UPDATE outbox SET state = 'sending' WHERE id = ?", arguments: [item.id])
            }
            do {
                let fromEmail = accountEmails[item.accountId] ?? ""
                let raw = MimeBuilder.build(
                    fromEmail: fromEmail,
                    to: item.toList, cc: item.ccList, bcc: item.bccList,
                    subject: item.subject, bodyText: item.bodyText, bodyHTML: item.bodyHTML,
                    quotedText: item.quotedText, quotedHTML: item.quotedHTML,
                    attachments: item.attachments,
                    inReplyTo: item.inReplyTo, references: item.references)
                let client = GmailClient(accountId: item.accountId, tokens: tokens)
                let sent = try await client.send(raw: raw, threadId: item.threadId)
                // The row knows the draft's current message id; the item's is
                // from when Send was tapped, and a push may have landed since.
                let row = (try? await db.localDraft(id: item.localDraftId)) ?? nil
                let draftMessageId = row.map(\.draftMessageId).flatMap { $0.isEmpty ? nil : $0 }
                    ?? item.draftMessageId
                if !draftMessageId.isEmpty {
                    // The send replaced this draft: delete it from Gmail, then
                    // from the local cache. Gmail's history feed doesn't report
                    // draft deletions, so without the local purge the message
                    // keeps showing as a draft until the next launch's repair.
                    // If the server delete fails, leave the local row alone so
                    // the two stay in agreement.
                    do {
                        try await client.deleteDraft(messageId: draftMessageId)
                        try await db.purgeDraft(accountId: item.accountId,
                                                messageId: draftMessageId)
                    } catch {}
                }
                _ = try? await db.writer.write { db in
                    try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [item.id])
                }
                // A send that started from a local draft retires it too: the
                // message has gone, so the local copy is no longer owed to
                // Gmail and must not be pushed back as a draft.
                if !item.localDraftId.isEmpty {
                    try? await db.deleteLocalDraft(id: item.localDraftId)
                }
                // The delivered message's own thread — for a new conversation
                // Gmail assigns one, so this isn't always item.threadId.
                onSent?(item.accountId, sent.threadId)
            } catch {
                await recordFailure(item, error)
            }
        }
        await publishSummary()
    }

    /// Decides what a failed send does next, and writes it down.
    ///
    /// Internal rather than private so a test can drive the one branch that
    /// matters here without a Gmail round trip.
    func recordFailure(_ item: OutboxItem, _ error: Error) async {
        let attempts = item.attempts + 1
        let offline = !network.isOnline
        let disposition = SendFailure.disposition(for: error)
        // Losing the link mid-request isn't the message's fault whatever the
        // error says — the monitor seeing the path drop outranks the
        // classification.
        let retrying = offline
            || (disposition == .retry && attempts < SendFailure.maxAttempts)
        let nextState = retrying ? "scheduled" : "failed"
        // Offline, the retry waits on the link coming back rather than on a
        // clock, so the counter isn't advanced and the outage can't exhaust
        // the attempt budget.
        let storedAttempts = offline ? item.attempts : attempts
        let nextAt = offline
            ? Date().addingTimeInterval(30)
            : Date().addingTimeInterval(SendFailure.backoff(attempts: attempts))
        _ = try? await db.writer.write { db in
            try db.execute(sql: """
                UPDATE outbox SET state = ?, lastError = ?, attempts = ?, sendAt = ?
                WHERE id = ?
                """,
                arguments: [nextState, error.localizedDescription, storedAttempts,
                            nextAt, item.id])
        }
        // The message is still in the queue and still going out. The user
        // was last told "Sending in 5s", so silence here reads as sent and
        // the next thing they see is an error — tell them it's waiting.
        if retrying {
            onSendRetrying?(OutboxRetry(id: item.id, subject: item.subject,
                                        attempts: storedAttempts,
                                        nextAttemptAt: nextAt, offline: offline))
        }
    }
}

/// A send whose attempt failed and that is going back to waiting.
///
/// Deliberately not an error: nothing is lost, nothing is owed to the user,
/// and the only thing they need is to know the message is still queued.
public struct OutboxRetry: Equatable, Sendable {
    public let id: String
    public let subject: String
    /// Attempts counted against the message so far — an outage doesn't
    /// advance this, so it stays a measure of the message's own trouble.
    public let attempts: Int
    /// When the next attempt is due.
    public let nextAttemptAt: Date
    /// The monitor saw the path drop, as against a link that claims to be
    /// there and still can't reach Gmail — the train-window case.
    public let offline: Bool

    public init(id: String, subject: String, attempts: Int,
                nextAttemptAt: Date, offline: Bool) {
        self.id = id
        self.subject = subject
        self.attempts = attempts
        self.nextAttemptAt = nextAttemptAt
        self.offline = offline
    }
}

/// What the outbox currently holds, for the status line.
public struct OutboxSummary: Equatable, Sendable {
    /// Sends waiting to go out — queued offline, backing off, or scheduled
    /// for later by the user.
    public var queued: Int = 0
    /// Sends that gave up and need the user.
    public var failed: Int = 0

    public init(queued: Int = 0, failed: Int = 0) {
        self.queued = queued
        self.failed = failed
    }

    public var isEmpty: Bool { queued == 0 && failed == 0 }

    static func fetch(_ db: Database) throws -> OutboxSummary {
        let row = try Row.fetchOne(db, sql: """
            SELECT
                SUM(CASE WHEN state IN ('scheduled','sending') THEN 1 ELSE 0 END) AS queued,
                SUM(CASE WHEN state = 'failed' THEN 1 ELSE 0 END) AS failed
            FROM outbox
            """)
        return OutboxSummary(queued: row?["queued"] ?? 0, failed: row?["failed"] ?? 0)
    }
}
