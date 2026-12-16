import Foundation
import GRDB

/// Everything the composer holds, in a form that can be written to disk.
///
/// The app's own `ComposeDraft` is a SwiftUI value type with a transient
/// identity; this is its durable twin. Encoded as JSON into one column rather
/// than spread over columns, because the composer's shape changes more often
/// than the schema should: a new compose field becomes an optional here and
/// old rows keep decoding.
public struct DraftPayload: Codable, Sendable, Hashable {
    public var accountId: String
    public var to: String
    public var cc: String
    public var bcc: String
    public var subject: String
    public var body: String
    public var bodyHTML: String
    public var attachments: [ComposeAttachment]
    public var quotedText: String
    public var quotedHTML: String?
    public var threadId: String?
    public var inReplyTo: String
    public var references: String

    public init(accountId: String, to: String = "", cc: String = "", bcc: String = "",
                subject: String = "", body: String = "", bodyHTML: String = "",
                attachments: [ComposeAttachment] = [],
                quotedText: String = "", quotedHTML: String? = nil,
                threadId: String? = nil, inReplyTo: String = "", references: String = "") {
        self.accountId = accountId
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.bodyHTML = bodyHTML
        self.attachments = attachments
        self.quotedText = quotedText
        self.quotedHTML = quotedHTML
        self.threadId = threadId
        self.inReplyTo = inReplyTo
        self.references = references
    }

    /// Nothing typed worth keeping. An untouched reply carries a quoted trail
    /// and a subject it was opened with, so those don't count as content.
    public var isEmpty: Bool {
        [to, cc, bcc, body, bodyHTML].allSatisfy {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } && attachments.isEmpty
    }
}

/// A draft as it exists on this machine, whether or not Gmail knows about it.
///
/// Drafts used to live only on Gmail: autosave built a MIME message and
/// POSTed it, and a failure left `lastError` set and the text nowhere. Close
/// the composer on a plane and the draft was gone. Now every autosave writes
/// here first — a local write can't fail for want of a network — and the
/// Gmail copy is a push that happens when it can.
public struct LocalDraft: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord, Identifiable {
    public static let databaseTableName = "local_draft"

    /// Stable for the life of the draft, across relaunches. A draft opened
    /// from Gmail uses a id derived from its message id, so reopening the
    /// same draft lands on the same row instead of forking a second copy.
    public var id: String
    public var accountId: String
    /// JSON of `DraftPayload`.
    public var payload: String
    /// Gmail's stable draft id, once a push has reported one ("" if never
    /// pushed). The message id changes on every update; the draft id doesn't.
    public var gmailDraftId: String
    public var draftMessageId: String
    public var updatedAt: Date
    /// When the current content was last accepted by Gmail. nil means the
    /// local copy is ahead of the server's — the push still owes.
    public var syncedAt: Date?
    public var lastError: String?

    public init(id: String, accountId: String, payload: String,
                gmailDraftId: String = "", draftMessageId: String = "",
                updatedAt: Date = Date(), syncedAt: Date? = nil, lastError: String? = nil) {
        self.id = id
        self.accountId = accountId
        self.payload = payload
        self.gmailDraftId = gmailDraftId
        self.draftMessageId = draftMessageId
        self.updatedAt = updatedAt
        self.syncedAt = syncedAt
        self.lastError = lastError
    }

    /// The id a draft opened from a Gmail message reuses.
    public static func id(forGmailMessage messageId: String) -> String {
        "gmail:" + messageId
    }

    public var decodedPayload: DraftPayload? {
        guard let data = payload.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(DraftPayload.self, from: data)
    }

    /// True when Gmail hasn't got this content yet.
    public var needsPush: Bool { syncedAt == nil }
}

public extension AppDatabase {

    /// Writes the composer's current content locally, creating the row or
    /// replacing its content. Marks it unsynced: any push that was valid for
    /// the previous content isn't valid for this.
    ///
    /// Keeps whatever Gmail ids the row already learned, so a save made while
    /// offline doesn't forget which server-side draft it is updating. Ids the
    /// row already has win over the caller's: a composer can be a push behind.
    func saveLocalDraft(id: String, accountId: String, payload: DraftPayload,
                        gmailDraftId: String = "", draftMessageId: String = "",
                        at date: Date = Date()) async throws {
        let json = String(data: try JSONEncoder().encode(payload), encoding: .utf8) ?? "{}"
        try await writer.write { db in
            try db.execute(sql: """
                INSERT INTO local_draft
                    (id, accountId, payload, gmailDraftId, draftMessageId, updatedAt, syncedAt, lastError)
                VALUES (?, ?, ?, ?, ?, ?, NULL, NULL)
                ON CONFLICT(id) DO UPDATE SET
                    accountId = excluded.accountId,
                    payload = excluded.payload,
                    gmailDraftId = CASE WHEN local_draft.gmailDraftId = ''
                        THEN excluded.gmailDraftId ELSE local_draft.gmailDraftId END,
                    draftMessageId = CASE WHEN local_draft.draftMessageId = ''
                        THEN excluded.draftMessageId ELSE local_draft.draftMessageId END,
                    updatedAt = excluded.updatedAt,
                    syncedAt = NULL,
                    lastError = NULL
                """,
                arguments: [id, accountId, json, gmailDraftId, draftMessageId, date])
        }
    }

    /// Records that Gmail accepted this content, under these ids.
    ///
    /// `contentUpdatedAt` is the `updatedAt` the push was built from. If the
    /// row has moved on since (the user kept typing while the request was in
    /// flight) the ids are still recorded — they're what the next push must
    /// update — but the row stays unsynced, so that newer text gets pushed
    /// too instead of being stranded locally.
    func markLocalDraftPushed(id: String, gmailDraftId: String, draftMessageId: String,
                              contentUpdatedAt: Date, at date: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(sql: """
                UPDATE local_draft SET
                    gmailDraftId = ?,
                    draftMessageId = ?,
                    lastError = NULL,
                    syncedAt = CASE WHEN updatedAt <= ? THEN ? ELSE NULL END
                WHERE id = ?
                """,
                arguments: [gmailDraftId, draftMessageId, contentUpdatedAt, date, id])
        }
    }

    func recordLocalDraftPushFailure(id: String, error: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE local_draft SET lastError = ? WHERE id = ?",
                           arguments: [error, id])
        }
    }

    func deleteLocalDraft(id: String) async throws {
        _ = try await writer.write { db in
            try db.execute(sql: "DELETE FROM local_draft WHERE id = ?", arguments: [id])
        }
    }

    func localDraft(id: String) async throws -> LocalDraft? {
        try await writer.read { db in try LocalDraft.fetchOne(db, key: id) }
    }

    /// The row holding this Gmail draft message.
    func localDraft(accountId: String, messageId: String) async throws -> LocalDraft? {
        try await writer.read { db in
            try LocalDraft
                .filter(sql: "accountId = ? AND (draftMessageId = ? OR (id = ? AND draftMessageId = ''))",
                        arguments: [accountId, messageId, LocalDraft.id(forGmailMessage: messageId)])
                .order(sql: "updatedAt DESC")
                .fetchOne(db)
        }
    }

    /// An unfinished reply to this exact message, so tapping Reply again
    /// carries on with it instead of starting a second one.
    ///
    /// A row outlives its draft when the draft is sent or deleted on another
    /// device, so a pushed one only counts while its message is still in the
    /// thread — or was pushed too recently for a sync to have brought it in.
    func unfinishedReply(accountId: String, threadId: String, inReplyTo: String,
                         now: Date = Date()) async throws -> LocalDraft? {
        guard !inReplyTo.isEmpty else { return nil }
        return try await writer.read { db in
            try LocalDraft
                .filter(sql: """
                    accountId = ?
                    AND json_extract(payload, '$.threadId') = ?
                    AND json_extract(payload, '$.inReplyTo') = ?
                    AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.localDraftId = local_draft.id)
                    AND (syncedAt IS NULL OR syncedAt > ? OR EXISTS (
                        SELECT 1 FROM message m WHERE m.accountId = local_draft.accountId
                          AND m.id = local_draft.draftMessageId AND m.isDraft = 1))
                    """, arguments: [accountId, threadId, inReplyTo, now.addingTimeInterval(-120)])
                .order(sql: "updatedAt DESC")
                .fetchAll(db)
                .first { $0.decodedPayload?.isEmpty == false }
        }
    }

    /// True once a send has taken this draft: it must not go to Drafts too.
    func isQueuedToSend(localDraftId: String) async throws -> Bool {
        try await writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM outbox WHERE localDraftId = ?)",
                              arguments: [localDraftId]) ?? false
        }
    }

    /// Drafts whose local content Gmail hasn't accepted, oldest first.
    ///
    /// `quietFor` holds back rows touched in the last few seconds: an open
    /// composer pushes its own saves. One a send has taken is the outbox's.
    func localDraftsNeedingPush(quietFor: TimeInterval = 10,
                                now: Date = Date()) async throws -> [LocalDraft] {
        try await writer.read { db in
            try LocalDraft
                .filter(sql: """
                    syncedAt IS NULL AND updatedAt <= ?
                    AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.localDraftId = local_draft.id)
                    """,
                        arguments: [now.addingTimeInterval(-quietFor)])
                .order(sql: "updatedAt ASC")
                .fetchAll(db)
        }
    }

    func allLocalDrafts() async throws -> [LocalDraft] {
        try await writer.read { db in
            try LocalDraft.order(sql: "updatedAt DESC").fetchAll(db)
        }
    }

    /// How many drafts are still only on this machine — the number the UI
    /// shows so "saved" never silently means "saved nowhere Gmail can see".
    func unsyncedLocalDraftCount() async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM local_draft WHERE syncedAt IS NULL") ?? 0
        }
    }
}
