import Foundation
import GRDB

/// An unsent message that Gmail doesn't know about, shown in Drafts
/// alongside the ones it does.
///
/// Drafts used to mean one thing — threads carrying Gmail's DRAFT label —
/// and two kinds of unsent message lived nowhere a person could look: a
/// draft saved on this device that hasn't been pushed yet, and a message
/// sitting in the outbox. The second is the one that reads as data loss: you
/// hit send, the link was weak, and the message is in neither Sent nor
/// Drafts. The count in the footer is not a place you can look at it. So
/// both now appear in Drafts, marked for what they are.
public enum PendingKind: String, Sendable, Hashable {
    /// Typed here, Gmail hasn't got it yet.
    case localDraft
    /// In the outbox, waiting to go out.
    case queued
    /// In the outbox, gave up — the user has to retry it.
    case failed

    /// The row's badge.
    public var badge: String {
        switch self {
        case .localDraft: return "ON THIS MAC"
        case .queued: return "QUEUED"
        case .failed: return "FAILED"
        }
    }

    public var help: String {
        switch self {
        case .localDraft: return "Saved on this device — Gmail hasn't got it yet"
        case .queued: return "Queued to send — it'll go when the connection allows"
        case .failed: return "Couldn't be sent — open it to edit, or retry from the palette"
        }
    }
}

public extension MailThread {

    /// Thread ids of the synthesised rows: `pending:<kind>:<source row id>`.
    /// A Gmail thread id is never of this shape, so `key` stays unique and
    /// the kind travels with the row — `MailThread` is the `thread` table's
    /// record type and can't carry a column that table hasn't got.
    private static let pendingPrefix = "pending:"

    /// What this row is, or nil for an ordinary Gmail thread.
    var pendingKind: PendingKind? {
        guard id.hasPrefix(Self.pendingPrefix) else { return nil }
        let rest = id.dropFirst(Self.pendingPrefix.count)
        guard let slash = rest.firstIndex(of: ":") else { return nil }
        return PendingKind(rawValue: String(rest[rest.startIndex..<slash]))
    }

    /// The `local_draft.id` or `outbox.id` behind this row.
    var pendingSourceId: String? {
        guard id.hasPrefix(Self.pendingPrefix) else { return nil }
        let rest = id.dropFirst(Self.pendingPrefix.count)
        guard let slash = rest.firstIndex(of: ":") else { return nil }
        return String(rest[rest.index(after: slash)...])
    }

    /// Builds a list row for something that isn't a thread. Unread is off
    /// (nothing arrived), the "has draft" dot is on (it is one), and the date
    /// is whenever it was last touched, so it sorts with the rest.
    static func pending(kind: PendingKind, accountId: String, sourceId: String,
                        subject: String, snippet: String, recipients: String,
                        date: Date, hasAttachments: Bool) -> MailThread {
        MailThread(accountId: accountId,
                   id: pendingPrefix + kind.rawValue + ":" + sourceId,
                   subject: subject.isEmpty ? "(no subject)" : subject,
                   snippet: snippet,
                   lastDate: date,
                   isUnread: false,
                   isStarred: false,
                   participants: recipients.isEmpty ? "(no recipient)" : recipients,
                   messageCount: 1,
                   category: "other",
                   hasDraft: true,
                   hasAttachments: hasAttachments)
    }

    /// Every unsent message of ours that Gmail has no thread for, newest
    /// first.
    ///
    /// Read inside the Drafts observation, so a save, a queued send or a
    /// delivery re-delivers that list the way a sync commit does.
    static func pendingDrafts(_ db: Database, limit: Int = 300) throws -> [MailThread] {
        var rows: [MailThread] = []

        // Queued and given-up sends. `sending` is in flight right now; it
        // still shows, because vanishing for the length of an attempt is how
        // a message comes to look lost.
        let items = try OutboxItem
            .filter(sql: "state IN ('scheduled', 'sending', 'failed')")
            .order(sql: "sendAt DESC")
            .limit(limit)
            .fetchAll(db)
        for item in items {
            rows.append(.pending(
                kind: item.state == "failed" ? .failed : .queued,
                accountId: item.accountId, sourceId: item.id,
                subject: item.subject,
                snippet: item.state == "failed" ? (item.lastError ?? item.bodyText)
                                                : item.bodyText,
                recipients: item.toList,
                date: item.sendAt,
                hasAttachments: !item.attachments.isEmpty))
        }

        // Drafts this device holds that Gmail has never seen. One Gmail has
        // a copy of (`draftMessageId` non-empty) is already a row in the
        // list by its DRAFT label, and one that a send has picked up is in
        // the outbox rows above — neither should appear twice.
        let drafts = try LocalDraft
            .filter(sql: """
                syncedAt IS NULL AND draftMessageId = ''
                AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.localDraftId = local_draft.id)
                """)
            .order(sql: "updatedAt DESC")
            .limit(limit)
            .fetchAll(db)
        for draft in drafts {
            guard let payload = draft.decodedPayload, !payload.isEmpty else { continue }
            rows.append(.pending(
                kind: .localDraft,
                accountId: draft.accountId, sourceId: draft.id,
                subject: payload.subject,
                snippet: payload.body,
                recipients: payload.to,
                date: draft.updatedAt,
                hasAttachments: !payload.attachments.isEmpty))
        }

        return rows.sorted { $0.lastDate > $1.lastDate }
    }
}
