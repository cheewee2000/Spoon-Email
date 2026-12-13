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
            while !Task.isCancelled {
                await pump()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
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
        _ = try? await db.writer.write { db in
            try db.execute(sql: """
                UPDATE outbox SET sendAt = ?, attempts = 0
                WHERE state = 'scheduled' AND attempts > 0
                """, arguments: [Date()])
        }
        await pump()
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
                if !item.draftMessageId.isEmpty {
                    // The send replaced this draft: delete it from Gmail, then
                    // from the local cache. Gmail's history feed doesn't report
                    // draft deletions, so without the local purge the message
                    // keeps showing as a draft until the next launch's repair.
                    // If the server delete fails, leave the local row alone so
                    // the two stay in agreement.
                    do {
                        try await client.deleteDraft(messageId: item.draftMessageId)
                        try await db.purgeDraft(accountId: item.accountId,
                                                messageId: item.draftMessageId)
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
    private func recordFailure(_ item: OutboxItem, _ error: Error) async {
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
