import Foundation
import GRDB
import MailCore

/// Which accounts are still fetching their history, and how far each has got.
///
/// The footer's status line says "Syncing older mail (…)" while a backfill
/// page is in flight, but it is transient: idle, it falls back to the version
/// number, which reads the same whether an account finished months ago or has
/// another 200k threads to pull. `account.backfillDone` is the durable answer
/// and was never surfaced — this puts it on the account's rail row, so the
/// state survives a relaunch and can be read at a glance.
///
/// Observes `account` only. The thread counts are fetched when the
/// observation fires rather than from inside it: reading `thread` in the
/// tracked block would re-run this on every sync commit, and a sync pass
/// commits once per thread — hundreds a minute, each one a `COUNT(*)` per
/// account. The tracked query carries `backfillPageToken`, which the backfill
/// writes once per page, so the counts refresh at that same few-seconds
/// cadence and at the same cost the status line already pays.
@MainActor
final class SyncProgress: ObservableObject {
    /// Accounts whose history is still being walked → threads stored so far.
    /// An account absent from this map has its full history.
    @Published private(set) var backfilling: [String: Int] = [:]
    /// Gmail's thread count per account, asked once per launch: what
    /// "so far" is out of.
    @Published private(set) var totals: [String: Int] = [:]

    private let db: AppDatabase
    private let total: (String) async -> Int?
    private var cancellable: AnyDatabaseCancellable?

    init(db: AppDatabase, total: @escaping (String) async -> Int?) {
        self.db = db
        self.total = total
        let observation = ValueObservation.trackingConstantRegion { db in
            // The page token is in the value, not just the filter, so each
            // page's write delivers a change and the counts move.
            try Row.fetchAll(db, sql: """
                SELECT id, COALESCE(backfillPageToken, '') AS token
                FROM account WHERE backfillDone = 0 ORDER BY sortOrder
                """)
            .map { (($0["id"] as String), ($0["token"] as String)) }
        }
        .map { $0.map(\.0) }
        .removeDuplicates { _, _ in false }
        cancellable = observation.start(in: db.writer, scheduling: .async(onQueue: .main)) { error in
            print("backfill observation error: \(error)")
        } onChange: { [weak self] ids in
            self?.recount(ids)
        }
    }

    /// Still pulling history, so this account's older mail may not be
    /// searchable or in the lists yet.
    func isBackfilling(_ accountId: String) -> Bool { backfilling[accountId] != nil }

    /// Threads stored for an account mid-backfill, `nil` once it's complete.
    func threadsSoFar(_ accountId: String) -> Int? { backfilling[accountId] }

    /// Roughly how many threads an account has still to fetch; `nil` when
    /// it's complete or Gmail hasn't said how big the mailbox is. Gmail's
    /// total may count spam and trash, which the backfill skips, so this is
    /// approximate and the marker clearing is what says "done".
    func threadsLeft(_ accountId: String) -> Int? {
        guard let soFar = backfilling[accountId], let total = totals[accountId] else { return nil }
        return max(0, total - soFar)
    }

    /// The same, across every account still fetching.
    var threadsLeft: Int? {
        let left = backfilling.keys.compactMap(threadsLeft)
        return left.isEmpty ? nil : left.reduce(0, +)
    }

    private func recount(_ ids: [String]) {
        guard !ids.isEmpty else { backfilling = [:]; return }
        Task { [db] in
            let counts: [String: Int] = (try? await db.writer.read { db in
                var out: [String: Int] = [:]
                for id in ids {
                    out[id] = try Int.fetchOne(
                        db, sql: "SELECT COUNT(*) FROM thread WHERE accountId = ?", arguments: [id]) ?? 0
                }
                return out
            }) ?? [:]
            await MainActor.run { self.backfilling = counts }
            for id in ids where self.totals[id] == nil {
                if let n = await self.total(id) { self.totals[id] = n }
            }
        }
    }
}
