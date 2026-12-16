import Foundation

/// The Gmail calls a draft push makes, so a test can stand in for the server.
public protocol DraftRemote: Sendable {
    func createDraft(raw: Data, threadId: String?) async throws -> (draftId: String, messageId: String)
    func updateDraft(draftId: String, raw: Data, threadId: String?) async throws -> (draftId: String, messageId: String)?
    func updateDraft(messageId: String, raw: Data, threadId: String?) async throws -> (draftId: String, messageId: String)?
    func findDraft(marker: String, threadId: String?) async throws -> (draftId: String, messageId: String)?
    func deleteDraft(messageId: String) async throws
}

extension GmailClient: DraftRemote {}

/// The only road from a `local_draft` row to Gmail.
///
/// The composer and the background flush each used to push for themselves,
/// with whatever Gmail ids they happened to hold. On a phone a push can take
/// the best part of a minute (rate limits, weak signal), and anything that
/// pushed the same draft meanwhile — the flush, a reopened composer — didn't
/// know it existed yet and created another. So: one push per draft at a time,
/// and the ids come from the row, never from the caller.
@MainActor
public final class DraftPusher {
    public typealias Ids = (draftId: String, messageId: String)

    private let db: AppDatabase
    private let remote: (String) -> any DraftRemote
    private let fromEmail: (String) -> String
    private let defaults: UserDefaults
    private var running: [String: Task<Ids?, Error>] = [:]
    /// Gmail gives a draft a new message id on every update. Until a sync
    /// replaces the old message in the list, this says whose it was.
    private var superseded: [String: String] = [:]

    private static let attemptedKey = "draftCreatesUnconfirmed"

    public init(db: AppDatabase, remote: @escaping (String) -> any DraftRemote,
                fromEmail: @escaping (String) -> String, defaults: UserDefaults = .standard) {
        self.db = db
        self.remote = remote
        self.fromEmail = fromEmail
        self.defaults = defaults
    }

    /// Brings Gmail up to date with the row. Waits for a push already under
    /// way on this draft, then sends only if something is still owed.
    /// nil when there is nothing to push (sent or discarded meanwhile).
    public func push(id: String) async throws -> Ids? {
        while let inFlight = running[id] { _ = try? await inFlight.value }
        let task = Task { @MainActor () throws -> Ids? in
            defer { running[id] = nil }
            return try await pushNow(id: id)
        }
        running[id] = task
        return try await task.value
    }

    /// The row behind a draft message shown in a thread, current or replaced.
    public func localDraft(accountId: String, messageId: String) async -> LocalDraft? {
        if let row = try? await db.localDraft(accountId: accountId, messageId: messageId) { return row }
        guard let id = superseded[messageId] else { return nil }
        return try? await db.localDraft(id: id)
    }

    private func pushNow(id: String) async throws -> Ids? {
        guard let row = try await db.localDraft(id: id), let p = row.decodedPayload,
              try await !db.isQueuedToSend(localDraftId: id) else { return nil }
        if !row.needsPush, !row.gmailDraftId.isEmpty { return (row.gmailDraftId, row.draftMessageId) }

        let raw = MimeBuilder.build(
            fromEmail: fromEmail(p.accountId),
            to: p.to, cc: p.cc, bcc: p.bcc,
            subject: p.subject, bodyText: p.body, bodyHTML: p.bodyHTML,
            quotedText: p.quotedText, quotedHTML: p.quotedHTML,
            attachments: p.attachments,
            inReplyTo: p.inReplyTo, references: p.references, draftMarker: id)
        let gmail = remote(p.accountId)

        var ids: Ids?
        if !row.gmailDraftId.isEmpty {
            ids = try await gmail.updateDraft(draftId: row.gmailDraftId, raw: raw, threadId: p.threadId)
        }
        if ids == nil, !row.draftMessageId.isEmpty {
            ids = try await gmail.updateDraft(messageId: row.draftMessageId, raw: raw, threadId: p.threadId)
        }
        // An earlier create whose answer never came (the phone was locked, the
        // signal dropped) may have landed. Look for it before making another.
        if ids == nil, unconfirmed.contains(id),
           let found = try await gmail.findDraft(marker: id, threadId: p.threadId) {
            ids = try await gmail.updateDraft(draftId: found.draftId, raw: raw, threadId: p.threadId)
        }
        if ids == nil {
            unconfirmed.insert(id)
            do {
                ids = try await gmail.createDraft(raw: raw, threadId: p.threadId)
            } catch let e as MailError {
                unconfirmed.remove(id)   // Gmail answered, and the answer was no
                throw e
            }
        }
        guard let ids else { return nil }

        // Sent or discarded while this was on the wire: the copy just written
        // belongs to nobody.
        guard try await db.localDraft(id: id) != nil else {
            unconfirmed.remove(id)
            try? await gmail.deleteDraft(messageId: ids.messageId)
            return nil
        }
        try await db.markLocalDraftPushed(id: id, gmailDraftId: ids.draftId,
                                          draftMessageId: ids.messageId,
                                          contentUpdatedAt: row.updatedAt)
        unconfirmed.remove(id)
        if !row.draftMessageId.isEmpty, row.draftMessageId != ids.messageId {
            superseded[row.draftMessageId] = id
        }
        return ids
    }

    /// Creates sent but not answered. On disk, because the usual reason for
    /// no answer is iOS ending the app.
    private var unconfirmed: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.attemptedKey) ?? []) }
        set { defaults.set(Array(newValue), forKey: Self.attemptedKey) }
    }
}
