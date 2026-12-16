import Foundation
import SwiftUI
#if os(iOS)
import UIKit
import WidgetKit
#endif
import GRDB
import MailCore
#if os(macOS)
import AppKit
#endif

/// Where an in-flight unsubscribe currently stands.
enum UnsubscribeStage: Equatable {
    case working
    case browserPending(URL)   // web form opened; user confirms when done
    case done(String)
    case failed(String)
}

struct UnsubscribeSession: Identifiable {
    let id = UUID()
    var thread: MailThread
    var sender: String
    var links: Unsubscriber.Links
    var stage: UnsubscribeStage

    /// Human-readable description of how we'll unsubscribe.
    var method: String {
        if links.https != nil {
            return links.oneClick
                ? "One-click unsubscribe (RFC 8058) — sent directly to the sender's server."
                : "Opens the sender's unsubscribe page in your browser."
        }
        return "Sends an unsubscribe email to the sender's list address."
    }
}

@MainActor
final class SyncStatus: ObservableObject {
    @Published var text: String?
}

@MainActor
final class AppModel: ObservableObject {
    /// One instance per process. The iOS background-refresh handler runs in
    /// launches where no window ever appears, and it needs the same database,
    /// sync engine and notifier the UI would have used.
    static let shared = AppModel()

    let db: AppDatabase
    let accountStore: AccountStore
    let syncEngine: SyncEngine
    let outbox: OutboxManager
    let notifier = MailNotifier()
    /// Per-account backfill state for the rail. Its own object for the same
    /// reason `status` is: it changes once per backfill page, and that must
    /// not re-evaluate every view that observes AppModel.
    let syncProgress: SyncProgress
    /// The rail's saved arrangement — which is also the board's column order
    /// and their widths. Owned here so model-level navigation and the canvas
    /// read one source.
    let order = SidebarOrder()

    @Published var lastError: String?
    /// Its own object, not @Published here: the 20s poll changes it once per
    /// account plus a clear, and each change re-evaluated every view that
    /// observes AppModel (all ten board columns and their rows) to redraw
    /// one line of the sidebar footer.
    let status = SyncStatus()
    var syncStatus: String? {
        get { status.text }
        set { if status.text != newValue { status.text = newValue } }
    }

    /// What the footer says about connectivity and the queue, or nil when
    /// there's nothing to report (online, nothing waiting) and the sync
    /// status or version number should have the line instead.
    ///
    /// Offline outranks the queue: knowing why nothing is moving matters
    /// more than the count, and the count is in the same breath anyway.
    var offlineStatus: String? {
        var waiting: [String] = []
        if outboxSummary.queued > 0 {
            // "1 to send" was read as "one being sent". The queue is the
            // only place a message can be that is neither Sent nor Drafts,
            // so the line has to say waiting, not send.
            waiting.append("\(outboxSummary.queued) message\(outboxSummary.queued == 1 ? "" : "s") waiting to send")
        }
        if unsyncedDraftCount > 0 {
            waiting.append("\(unsyncedDraftCount) draft\(unsyncedDraftCount == 1 ? "" : "s") unsaved to Gmail")
        }
        if !isOnline {
            return waiting.isEmpty ? "Offline" : "Offline — " + waiting.joined(separator: ", ")
        }
        if outboxSummary.failed > 0 {
            return "\(outboxSummary.failed) send\(outboxSummary.failed == 1 ? "" : "s") failed"
        }
        return waiting.isEmpty ? nil : waiting.joined(separator: ", ")
    }
    /// Attachment shown in Quick Look; RootView binds it to .quickLookPreview.
    @Published var previewURL: URL?
    @Published var draft: ComposeDraft?
    @Published var undoToast: (id: String, until: Date, draft: ComposeDraft)?
    /// The mailbox filling the window, or `nil` for the board — the
    /// side-by-side view of every mailbox at once, which is where the app
    /// starts and where Escape always lands you.
    @Published var mailbox: MailboxFilter?
    @Published var selectedThread: MailThread?
    /// The row currently under the pointer, if any — triage hotkeys act on it
    /// in preference to the selection, so hover-then-keystroke works without a
    /// click (and on the board, which has no selection at all). Deliberately
    /// not @Published: no view renders from it, and hover churns too fast to
    /// be worth an objectWillChange per row crossing.
    var hoveredThread: MailThread?
    /// The list model behind the focused column, so keyboard triage and the
    /// palette act on the rows beside the reader. Weak: the column that
    /// created it owns it.
    weak var activeList: ThreadListModel?
    /// Which way the reader's last thread swap went (true = toward the next,
    /// lower row), so the incoming thread slides in from the side you moved.
    var readerSlideForward = true
    /// Account new messages are composed from. Replies ignore it — they always
    /// answer from the address the mail arrived at. `nil` means "no preference",
    /// which falls back to the first account.
    @Published var defaultComposeAccountId: String? =
        UserDefaults.standard.string(forKey: AppModel.defaultComposeKey) {
        didSet {
            UserDefaults.standard.set(defaultComposeAccountId, forKey: Self.defaultComposeKey)
        }
    }
    @Published var showPalette = false
    @Published var showBlocked = false
    /// First-run setup: collects the user's Google OAuth client ID before the
    /// sign-in flow can run.
    @Published var showClientSetup = false
    @Published var openUnreadCount = 0
    @Published var unsubscribe: UnsubscribeSession?
    /// False while the machine has no route out. Drives the footer's
    /// "Offline" line and decides whether a draft save even tries Gmail.
    @Published var isOnline = NetworkMonitor.shared.isOnline
    /// Sends waiting to go out, and sends that gave up.
    @Published var outboxSummary = OutboxSummary()
    /// Drafts whose text is on this machine but not yet on Gmail.
    @Published var unsyncedDraftCount = 0

    private var openUnreadCancellable: AnyDatabaseCancellable?
    private var backfillTask: Task<Void, Never>?
    private var networkObserver: UUID?
    /// The push of local drafts to Gmail, serialised so a reconnect and the
    /// periodic flush can't both create a draft from the same row.
    private var draftFlush: Task<Void, Never>?
    private lazy var draftPusher = DraftPusher(
        db: db,
        remote: { [unowned self] in accountStore.client(for: $0) },
        fromEmail: { [unowned self] in accountEmail($0) })
    /// `local_draft.id`s with a composer currently open on them. The flush
    /// leaves these to the composer's own save chain, which holds the Gmail
    /// ids it needs to update in place rather than duplicate.
    private var openComposeDraftIds: Set<String> = []

    static let undoWindow: TimeInterval = 10
    private static let defaultComposeKey = "defaultComposeAccountId"

    init() {
        do {
            db = try AppDatabase.open()
        } catch {
            fatalError("Cannot open database: \(error)")
        }
        accountStore = AccountStore(db: db, config: GoogleOAuthConfig(clientIDProvider: { Config.googleClientID }))
        syncEngine = SyncEngine(db: db, tokens: accountStore.tokens)
        outbox = OutboxManager(db: db, tokens: accountStore.tokens)
        syncProgress = SyncProgress(db: db) { [tokens = accountStore.tokens] id in
            try? await GmailClient(accountId: id, tokens: tokens, background: true).profile().threadsTotal
        }
        notifier.start()
        notifier.onOpenThread = { [weak self] accountId, threadId in
            self?.openThread(accountId: accountId, threadId: threadId)
        }
        Task {
            await syncEngine.setStatusHandler { [weak self] status in
                Task { @MainActor in self?.syncStatus = status }
            }
            await syncEngine.setAuthFailureHandler { [weak self] accountId in
                Task { @MainActor in self?.accountStore.markNeedsReauth(accountId) }
            }
            // A sync that landed is the only honest signal that a weak link
            // has turned usable — see OutboxManager.linkProvenWorking().
            await syncEngine.setSyncSuccessHandler { [weak self] _ in
                Task { @MainActor in self?.wakeOutbox() }
            }
            await syncEngine.setNewMailHandler { [weak self] items in
                Task { @MainActor in self?.notifier.post(items) }
            }
            await outbox.setOnSent { [weak self] accountId, threadId in
                Task { @MainActor in self?.didSend(accountId: accountId, threadId: threadId) }
            }
            await outbox.setOnQueueChanged { [weak self] summary in
                Task { @MainActor in self?.outboxSummary = summary }
            }
            await outbox.setOnSendRetrying { [weak self] retry in
                Task { @MainActor in self?.sendIsStillQueued(retry) }
            }
            await pushAccountEmails()
            await outbox.start()
            self.outboxSummary = await outbox.summary()
            // Anything the last run couldn't hand to Gmail — drafts typed
            // offline, then the app quit — goes now.
            self.flushLocalDrafts()
            syncNow()
            loadLabels()
            // Backfill deliberately does NOT start here — see
            // startBackfillIfNeeded().
        }
        startPolling()
        startNetworkWatch()
        // Sidebar badge: unread threads waiting in Open.
        openUnreadCancellable = ValueObservation
            .tracking { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM thread WHERE isOpen = 1 AND isUnread = 1") ?? 0
            }
            // Every commit to `thread` re-delivers this, and assigning an
            // unchanged count still publishes — a full redraw per synced thread.
            .removeDuplicates()
            .start(in: db.writer, scheduling: .async(onQueue: .main)) { _ in
            } onChange: { [weak self] count in
                self?.openUnreadCount = count
            }
        #if os(iOS)
        startWidgetSnapshots()
        #endif
    }

    #if os(iOS)
    private var widgetCancellable: AnyDatabaseCancellable?

    /// Keeps the home-screen widget's snapshot current: re-fetched whenever
    /// the threads it shows (or the two counts) change, written to the App
    /// Group container, and the widget told to redraw.
    private func startWidgetSnapshots() {
        widgetCancellable = ValueObservation
            .tracking { db -> (Int, Int, [MailThread]) in
                // Same shape as MailboxFilter.unified: the isInbox flag and
                // its partial index, not a walk of every INBOX label row.
                // `+t.isOpen` keeps the planner off the open/unread index,
                // which walked every unread thread ever (430k, 2.9s) on
                // each commit; the inbox index answers in 6ms.
                let unified = try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM thread t
                    WHERE t.isInbox = 1 AND +t.isOpen = 0 AND t.isUnread = 1
                      AND t.accountId IN (SELECT id FROM account WHERE includeInUnified = 1)
                    """) ?? 0
                let open = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM thread WHERE isOpen = 1 AND isUnread = 1") ?? 0
                let threads = try MailboxFilter.unified.fetch(db, limit: 8)
                return (unified, open, threads)
            }
            .removeDuplicates { $0 == $1 }
            .start(in: db.writer, scheduling: .async(onQueue: .main)) { _ in
            } onChange: { [weak self] unified, open, threads in
                guard let self else { return }
                let accounts = self.accountStore.accounts
                let items = threads.map { t in
                    let idx = accounts.firstIndex { $0.id == t.accountId } ?? 0
                    let hex = accounts.indices.contains(idx) ? accounts[idx].colorHex : nil
                    return WidgetSnapshot.Item(
                        accountId: t.accountId, threadId: t.id, participants: t.participants,
                        subject: t.subject, snippet: t.snippet, lastDate: t.lastDate,
                        isUnread: t.isUnread, isOpen: t.isOpen,
                        colorHex: hex ?? AccountPalette.defaultHex(index: idx))
                }
                WidgetSnapshotStore.save(WidgetSnapshot(generatedAt: .now, unifiedUnread: unified,
                                                        openUnread: open, threads: items))
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.widgetKind)
            }
    }
    #endif

    private func pushAccountEmails() async {
        let emails = Dictionary(uniqueKeysWithValues: accountStore.accounts.map { ($0.id, $0.email) })
        await outbox.updateAccountEmails(emails)
    }

    // MARK: - Accounts

    func addAccount() { addAccount(reconnecting: nil) }

    /// Re-runs sign-in for an account whose token Google rejected; the store
    /// swaps the tokens in place, so nothing is re-downloaded.
    func reconnect(_ account: Account) { addAccount(reconnecting: account.email) }

    private func addAccount(reconnecting email: String?) {
        // No client ID yet — collect it first; the setup sheet calls back
        // into this method once one is saved.
        guard Config.isConfigured else {
            showClientSetup = true
            return
        }
        Task {
            do {
                try await accountStore.addAccount(loginHint: email)
                await pushAccountEmails()
                syncNow()
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    func accountEmail(_ id: String) -> String {
        accountStore.accounts.first { $0.id == id }?.email ?? ""
    }

    func accountColor(_ id: String) -> Color {
        guard let idx = accountStore.accounts.firstIndex(where: { $0.id == id }) else { return .blue }
        if let hex = accountStore.accounts[idx].colorHex, let picked = Color(hex: hex) {
            return picked
        }
        return AccountPalette.defaultColor(index: idx)
    }

    /// `nil` hands the account back to its palette slot.
    func setAccountColor(_ account: Account, hex: String?) {
        Task { await accountStore.setColor(account, hex: hex) }
    }

    // MARK: - Search

    /// Bumped by ⌘F. A counter rather than a flag so pressing it again while
    /// the field already has focus still re-focuses it.
    @Published var focusSearchRequest = 0

    /// The board has no search field of its own, so ⌘F there opens Unified —
    /// the search is across all mail anyway — and focuses that.
    func focusSearch() {
        if mailbox == nil { navigate(to: .unified) }
        focusSearchRequest += 1
    }

    // MARK: - Sync

    /// New mail every 20s for as long as the process lives. Owned here, not by
    /// a view: on the Mac the app keeps running after the last window closes,
    /// and a view-owned timer would stop polling (and notifying) with it. On
    /// iOS the loop simply pauses while the process is suspended.
    private var pollTask: Task<Void, Never>?
    private var pollActivity: NSObjectProtocol?

    private func startPolling() {
        #if os(macOS)
        // Without this, App Nap throttles the sleep below once every window is
        // closed — which is exactly when the poll is the only source of mail.
        pollActivity = ProcessInfo.processInfo.beginActivity(
            options: .background, reason: "Polling for new mail")
        #endif
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                self?.syncNow()
                // Catches a draft whose push failed while online — a reconnect
                // isn't coming to trigger the flush in that case.
                self?.flushLocalDrafts()
            }
        }
    }

    /// New mail: history feed for every account. Fast, and safe to spam.
    func syncNow() { _ = syncPass() }

    /// The pass currently in flight. A second caller joins it rather than
    /// starting its own, which would bounce straight off the engine's
    /// per-account guard and return instantly — fine for the 20s timer,
    /// wrong for the background refresh, which has to *wait* for the fetch.
    private var syncTask: Task<Void, Never>?

    @discardableResult
    private func syncPass() -> Task<Void, Never>? {
        if let syncTask { return syncTask }
        let accounts = accountStore.accounts
        guard !accounts.isEmpty else { return nil }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.syncEngine.syncAll(accounts: accounts)
            self.syncTask = nil
        }
        syncTask = task
        return task
    }

    /// One incremental pass, awaited to completion. No backfill — this is for
    /// the callers that have to know when new mail has actually landed: the
    /// iOS background-refresh window (which reports back to the scheduler) and
    /// pull-to-refresh (which spins until this returns).
    func syncAndWait() async {
        await syncPass()?.value
        // The engine hands new mail to the notifier through a main-actor hop;
        // give that hop a chance to run before the process is suspended.
        try? await Task.sleep(nanoseconds: 250_000_000)
    }

    /// Old mail fills in on its own slow loop so it never delays new mail.
    /// Started from the UI rather than `init`, so a background-refresh launch
    /// — which never shows a window — spends its whole budget on new mail.
    func startBackfillIfNeeded() {
        guard backfillTask == nil else { return }
        backfillTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let accounts = self.accountStore.accounts
                if !accounts.isEmpty {
                    // Repair first: it's a bounded, finite job fixing mail you
                    // already have, and behind a 300-thread backfill chunk it
                    // would crawl. It stops asking for work once it's done.
                    await self.syncEngine.repairInlineImagesPass(accounts: accounts)
                    await self.syncEngine.backfillPass(accounts: accounts)
                }
                // Pacing lives in QuotaGate (the backfill client is
                // `background`), so this is just a breather between chunks.
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }

    // MARK: - Undo

    /// One reversible triage action. `perform` restores the state captured
    /// when the action ran, so undoing an archive of an Open thread puts it
    /// back in Open rather than the inbox.
    struct UndoableAction {
        let name: String
        let perform: () -> Void
    }

    @Published private var undoStack: [UndoableAction] = []

    private static let undoDepth = 20

    var canUndo: Bool { undoToast != nil || !undoStack.isEmpty }

    /// "Undo Archive" / "Undo Send" — drives the menu item's title.
    var undoTitle: String {
        if undoToast != nil { return "Undo Send" }
        guard let last = undoStack.last else { return "Undo" }
        return "Undo \(last.name)"
    }

    private func pushUndo(_ name: String, _ perform: @escaping () -> Void) {
        undoStack.append(UndoableAction(name: name, perform: perform))
        if undoStack.count > Self.undoDepth { undoStack.removeFirst() }
    }

    /// A pending send is always the most recent thing you did, so it wins.
    func undo() {
        if undoToast != nil { undoSend(); return }
        guard let action = undoStack.popLast() else { return }
        action.perform()
    }

    // MARK: - Labels

    /// The user-made labels of each account, name-sorted, for the context
    /// menu. System labels (INBOX, STARRED, CATEGORY_*…) are handled by the
    /// dedicated toggles and left out.
    @Published private(set) var userLabels: [String: [GmailClient.GLabel]] = [:]
    private var labelsLoadedAt: [String: Date] = [:]
    /// Set to ask for a label name; `move` also drops the thread from the
    /// inbox once the label is on.
    @Published var newLabelPrompt: (thread: MailThread, move: Bool)?
    @Published var newLabelName = ""

    /// Fetches the label list once per account (and again after an hour, or
    /// when `force`d — after creating one). One small request per account.
    func loadLabels(force: Bool = false) {
        for account in accountStore.accounts {
            if !force, let at = labelsLoadedAt[account.id], Date().timeIntervalSince(at) < 3600 { continue }
            labelsLoadedAt[account.id] = Date()
            let client = accountStore.client(for: account.id)
            Task { [weak self] in
                guard let labels = try? await client.listLabels() else { return }
                let user = labels
                    .filter { $0.type == "user" && $0.name.caseInsensitiveCompare("Open") != .orderedSame }
                    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                await MainActor.run { self?.userLabels[account.id] = user }
            }
        }
    }

    /// Every label currently on the thread — read synchronously (it's a
    /// handful of rows by primary key) so the menu can show check marks.
    func labelIds(of thread: MailThread) -> Set<String> {
        let ids = (try? db.writer.read { db in
            try String.fetchAll(db, sql: "SELECT labelId FROM thread_label WHERE accountId = ? AND threadId = ?",
                                arguments: [thread.accountId, thread.id])
        }) ?? []
        return Set(ids)
    }

    /// Puts one label on or takes it off, with undo. INBOX and the Open label
    /// route through their dedicated actions so the lists react the same way
    /// they do to a hotkey.
    func setLabel(_ labelId: String, on: Bool, for thread: MailThread) {
        if labelId == GmailLabels.inbox {
            if on { unarchive(thread) } else { archive(thread) }
            return
        }
        if labelId == GmailLabels.unread { markRead(thread, read: !on); return }
        if labelId == GmailLabels.starred, thread.isStarred != on { toggleStar(thread); return }
        let name = userLabels[thread.accountId]?.first { $0.id == labelId }?.name
            ?? labelId.capitalized
        pushUndo(on ? "Add \(name)" : "Remove \(name)") { [weak self] in
            guard let self else { return }
            Task {
                await self.syncEngine.modifyThread(accountId: thread.accountId, threadId: thread.id,
                                                   add: on ? [] : [labelId], remove: on ? [labelId] : [])
            }
        }
        ThreadListModel.noteUserAction()
        Task {
            await syncEngine.modifyThread(accountId: thread.accountId, threadId: thread.id,
                                          add: on ? [labelId] : [], remove: on ? [] : [labelId])
        }
    }

    /// Back to the inbox from Archived (or anywhere else).
    /// Gmail's "Not spam": drop SPAM and put the thread back in the inbox.
    func notSpam(_ thread: MailThread) {
        guard !isPendingRow(thread) else { return }
        ThreadListModel.hideEverywhere(thread.key)
        pushUndo("Not Spam") { [weak self] in
            guard let self else { return }
            ThreadListModel.unhideEverywhere(thread.key)
            Task {
                await self.syncEngine.modifyThread(accountId: thread.accountId, threadId: thread.id,
                                                   add: [GmailLabels.spam], remove: [GmailLabels.inbox])
            }
        }
        Task {
            await syncEngine.modifyThread(accountId: thread.accountId, threadId: thread.id,
                                          add: [GmailLabels.inbox], remove: [GmailLabels.spam])
        }
    }

    func unarchive(_ thread: MailThread) {
        pushUndo("Move to Inbox") { [weak self] in
            guard let self else { return }
            Task { await self.syncEngine.archive(accountId: thread.accountId, threadId: thread.id) }
        }
        ThreadListModel.unhideEverywhere(thread.key)
        Task { await syncEngine.unarchive(accountId: thread.accountId, threadId: thread.id, restoreOpen: false) }
    }

    /// Gmail's "move to folder": the label goes on and the thread leaves the
    /// inbox in one step.
    func move(_ thread: MailThread, toLabel labelId: String) {
        let wasOpen = thread.isOpen
        var remove = [GmailLabels.inbox]
        ThreadListModel.hideEverywhere(thread.key)
        pushUndo("Move") { [weak self] in
            guard let self else { return }
            ThreadListModel.unhideEverywhere(thread.key)
            Task {
                await self.syncEngine.modifyThread(accountId: thread.accountId, threadId: thread.id,
                                                   add: [], remove: [labelId])
                await self.syncEngine.unarchive(accountId: thread.accountId, threadId: thread.id,
                                                restoreOpen: wasOpen)
            }
        }
        Task {
            // Archiving also clears Open, same as the archive action.
            if let openId = await syncEngine.openLabel(accountId: thread.accountId) { remove.append(openId) }
            await syncEngine.modifyThread(accountId: thread.accountId, threadId: thread.id,
                                          add: [labelId], remove: remove)
        }
    }

    func promptNewLabel(for thread: MailThread, move: Bool) {
        newLabelName = ""
        newLabelPrompt = (thread, move)
    }

    /// Creates the label the prompt asked for, then applies it (or moves the
    /// thread into it).
    func createLabelFromPrompt() {
        guard let prompt = newLabelPrompt else { return }
        let name = newLabelName.trimmingCharacters(in: .whitespaces)
        newLabelPrompt = nil
        newLabelName = ""
        guard !name.isEmpty else { return }
        let client = accountStore.client(for: prompt.thread.accountId)
        Task { [weak self] in
            do {
                let label = try await client.createLabel(name: name)
                guard let self else { return }
                await MainActor.run {
                    self.loadLabels(force: true)
                    if prompt.move { self.move(prompt.thread, toLabel: label.id) }
                    else { self.setLabel(label.id, on: true, for: prompt.thread) }
                }
            } catch {
                await MainActor.run { self?.lastError = "Couldn't create label: \(error.localizedDescription)" }
            }
        }
    }

    // MARK: - Thread actions

    /// A Drafts row that isn't a Gmail thread (a queued send, a draft only
    /// this device has). Gmail has never heard of its id, so every triage
    /// action has to leave it alone — the composer is its only verb.
    private func isPendingRow(_ thread: MailThread) -> Bool { thread.pendingKind != nil }

    func archive(_ thread: MailThread) {
        guard !isPendingRow(thread) else { return }
        ThreadListModel.hideEverywhere(thread.key)
        pushUndo("Archive") { [weak self] in
            guard let self else { return }
            ThreadListModel.unhideEverywhere(thread.key)
            Task {
                await self.syncEngine.unarchive(accountId: thread.accountId, threadId: thread.id,
                                                restoreOpen: thread.isOpen)
            }
        }
        Task { await syncEngine.archive(accountId: thread.accountId, threadId: thread.id) }
    }

    /// `recordUndo: false` for the automatic mark-read when a thread is
    /// opened — that isn't a decision you made, and letting it onto the stack
    /// would bury the archive you actually want ⌘Z to reverse.
    func markRead(_ thread: MailThread, read: Bool, recordUndo: Bool = true) {
        guard !isPendingRow(thread) else { return }
        let wasUnread = thread.isUnread
        if recordUndo {
            pushUndo(read ? "Mark Read" : "Mark Unread") { [weak self] in
                guard let self else { return }
                Task {
                    await self.syncEngine.markRead(accountId: thread.accountId, threadId: thread.id,
                                                   read: !wasUnread)
                }
            }
        }
        ThreadListModel.noteUserAction()
        Task { await syncEngine.markRead(accountId: thread.accountId, threadId: thread.id, read: read) }
    }

    func toggleStar(_ thread: MailThread) {
        guard !isPendingRow(thread) else { return }
        let wasStarred = thread.isStarred
        pushUndo(wasStarred ? "Unstar" : "Star") { [weak self] in
            guard let self else { return }
            Task {
                await self.syncEngine.toggleStar(accountId: thread.accountId, threadId: thread.id,
                                                 starred: wasStarred)
            }
        }
        ThreadListModel.noteUserAction()
        Task { await syncEngine.toggleStar(accountId: thread.accountId, threadId: thread.id, starred: !wasStarred) }
    }

    /// "Open" = awaiting a reply / act on later. Lives in the Open mailbox
    /// instead of the inbox views until archived or toggled back.
    func toggleOpen(_ thread: MailThread) {
        guard !isPendingRow(thread) else { return }
        let wasOpen = thread.isOpen
        pushUndo(wasOpen ? "Close" : "Open") { [weak self] in
            guard let self else { return }
            ThreadListModel.unhideEverywhere(thread.key)
            Task {
                await self.syncEngine.setOpen(accountId: thread.accountId, threadId: thread.id,
                                              open: wasOpen)
            }
        }
        // Open/closed lists are disjoint, so wherever it's showing, it leaves.
        ThreadListModel.hideEverywhere(thread.key)
        Task { await syncEngine.setOpen(accountId: thread.accountId, threadId: thread.id, open: !wasOpen) }
    }

    // MARK: - Keyboard navigation

    func selectNext(in threads: [MailThread]) {
        guard !threads.isEmpty else { return }
        readerSlideForward = true
        guard let sel = selectedThread,
              let idx = threads.firstIndex(where: { $0.key == sel.key }) else {
            withAnimation(CWT.nav) { selectedThread = threads.first }
            return
        }
        if idx + 1 < threads.count {
            withAnimation(CWT.nav) { selectedThread = threads[idx + 1] }
        }
    }

    func selectPrevious(in threads: [MailThread]) {
        guard !threads.isEmpty else { return }
        guard let sel = selectedThread,
              let idx = threads.firstIndex(where: { $0.key == sel.key }) else {
            readerSlideForward = true
            withAnimation(CWT.nav) { selectedThread = threads.first }
            return
        }
        if idx > 0 {
            readerSlideForward = false
            withAnimation(CWT.nav) { selectedThread = threads[idx - 1] }
        }
    }

    /// Set by an arrow-key column hop: the newly focused column should select
    /// its top thread the moment its list becomes the active one (the column
    /// consumes this from its `focused` change — the hop itself can't reach
    /// the destination column's list, which lives in the column's view).
    var selectTopOnFocus = false

    /// Left/right arrows: hop focus to the neighboring board column, landing
    /// on its top email.
    func focusColumn(offset: Int) {
        let columns = order.boardItems.map(\.filter)
        guard !columns.isEmpty else { return }
        let destination: MailboxFilter?
        if let current = mailbox {
            if let idx = columns.firstIndex(of: current) {
                let next = idx + offset
                guard columns.indices.contains(next) else { return }
                destination = columns[next]
            } else if offset > 0 {
                // A stand-in column (an account, a box kept off the board)
                // sits at the far left, so only a step right leads anywhere.
                destination = columns.first
            } else {
                return
            }
        } else {
            // From the board home, either arrow steps into the strip at its
            // near end: right focuses the first column, left the last.
            destination = offset > 0 ? columns.first : columns.last
        }
        selectTopOnFocus = true
        navigate(to: destination)
    }

    /// Warm the reader's page cache for the threads next to `thread` in the
    /// active list, so e / j / k land on an already-rendered page.
    func prefetchNeighbors(of thread: MailThread) {
        // A row mid-collapse is the thread just archived: still in the array,
        // but nobody is going back to it — preloading it spent a web view
        // load on the main thread right as the next email slid in.
        let collapsing = activeList?.collapsing ?? []
        let threads = (activeList?.threads ?? []).filter { !collapsing.contains($0.key) }
        guard let idx = threads.firstIndex(where: { $0.key == thread.key }) else { return }
        // Each gets a fully loaded offscreen web view, +2 included: a second
        // quick archive lands before a preload started on arrival can finish.
        for offset in [1, -1, 2] {
            let i = idx + offset
            if threads.indices.contains(i) {
                ThreadDetailModel.prefetch(db: db, thread: threads[i], warmView: true)
            }
        }
    }

    /// Archive the selection and advance to the next thread (Superhuman "e").
    func archiveSelected(in threads: [MailThread]) {
        guard let sel = selectedThread else { return }
        advanceReader(past: sel, in: threads)
        archive(sel)
    }

    // MARK: - Compose

    /// The account a brand-new message is sent from: the one pinned as default,
    /// falling back to the first when nothing is pinned (or the pinned account
    /// has since been removed).
    var defaultComposeAccount: Account? {
        accountStore.accounts.first { $0.id == defaultComposeAccountId }
            ?? accountStore.accounts.first
    }

    /// Pins — or, when passed the account already pinned, unpins — the address
    /// new messages default to.
    func setDefaultComposeAccount(_ accountId: String) {
        defaultComposeAccountId = defaultComposeAccountId == accountId ? nil : accountId
    }

    func compose() {
        guard let account = defaultComposeAccount else {
            lastError = "Add an account first."
            return
        }
        draft = ComposeDraft(accountId: account.id)
    }

    /// A mailto: link inside a message opens our own composer, not whatever
    /// the system has registered for mail. It's a new message rather than a
    /// reply, so it leaves from the default address like any other.
    func compose(to address: String) {
        guard let account = defaultComposeAccount else {
            lastError = "Add an account first."
            return
        }
        draft = ComposeDraft(accountId: account.id, to: address)
    }

    /// A mailto: link from another app, once Spoon is the default mail app.
    func compose(mailto url: URL) {
        guard let account = defaultComposeAccount else {
            lastError = "Add an account first."
            return
        }
        guard let link = MailtoLink.parse(url) else { return }
        draft = ComposeDraft(accountId: account.id,
                             to: link.to, cc: link.cc, bcc: link.bcc,
                             // bodyHTML stays empty: the composer builds its
                             // rich body from the plain text when it is.
                             subject: link.subject, body: link.body)
    }

    func reply(to thread: MailThread, all: Bool) {
        Task {
            guard let last = lastMessage(in: thread) else { return }
            let myEmail = accountEmail(thread.accountId).lowercased()
            // Replying to your own message answers the people you sent it to;
            // otherwise it answers the sender.
            let answering: [String] = last.fromEmail.lowercased() == myEmail
                ? AddressList.split(last.toList)
                : [last.fromName == last.fromEmail
                    ? last.fromEmail
                    : "\(last.fromName) <\(last.fromEmail)>"]
            let others = all
                ? AddressList.split(last.toList) + AddressList.split(last.ccList)
                : []
            let recipients = AddressList.replyRecipients(
                to: answering, others: others, me: myEmail)
            if var d = await unfinishedReply(to: last, in: thread) {
                if all {
                    // Reply All on a draft begun as Reply: add who's missing.
                    var seen = Set(AddressList.split([d.to, d.cc, d.bcc].joined(separator: ","))
                        .map(AddressList.email(of:)))
                    let missing = AddressList.unique(recipients.to + recipients.cc, seen: &seen)
                    d.cc = (AddressList.split(d.cc) + missing).joined(separator: ", ")
                }
                draft = d
                flash("Picked up your unfinished reply")
                return
            }
            let to = recipients.to.joined(separator: ", ")
            let cc = recipients.cc.joined(separator: ", ")
            let subject = thread.subject.hasPrefix("Re:") ? thread.subject : "Re: \(thread.subject)"
            let references = (last.referencesHeader + " " + last.messageIdHeader)
                .trimmingCharacters(in: .whitespaces)
            draft = ComposeDraft(
                accountId: thread.accountId, to: to, cc: cc, subject: subject,
                body: "",
                quotedText: quote(last), quotedHTML: replyQuoteHTML(last),
                threadId: thread.id, inReplyTo: last.messageIdHeader, references: references)
        }
    }

    func forward(_ thread: MailThread) {
        Task {
        guard let last = lastMessage(in: thread) else { return }
        let subject = thread.subject.hasPrefix("Fwd:") ? thread.subject : "Fwd: \(thread.subject)"
        let header = """
        ---------- Forwarded message ----------
        From: \(last.fromName) <\(last.fromEmail)>
        Date: \(last.date.formatted(date: .abbreviated, time: .shortened))
        Subject: \(thread.subject)
        To: \(last.toList)
        """
        let text = last.bodyText ?? MimeParser.stripHTML(last.bodyHTML ?? "")
        var quotedHTML: String?
        if let html = last.bodyHTML, !html.isEmpty {
            quotedHTML = "<div style=\"color:#555;font-size:12px;margin-top:12px\">"
                + ThreadHTML.escape(header).replacingOccurrences(of: "\n", with: "<br>")
                + "</div><br>" + html
        }
        let attachments = await attachments(of: last, html: quotedHTML ?? "")
        draft = ComposeDraft(accountId: thread.accountId, subject: subject,
                             body: "", attachments: attachments,
                             quotedText: header + "\n\n" + text,
                             quotedHTML: quotedHTML)
        }
    }

    /// Every part of a message being forwarded or a draft being reopened:
    /// images its HTML cites stay inline under their original content id;
    /// the rest ride as files.
    private func attachments(of m: Message, html: String) async -> [ComposeAttachment] {
        let parts: [Attachment] = (try? await db.writer.read { db in
            try Attachment.fetchAll(
                db,
                sql: "SELECT * FROM attachment WHERE accountId = ? AND messageId = ?",
                arguments: [m.accountId, m.id])
        }) ?? []
        guard !parts.isEmpty else { return [] }
        let client = accountStore.client(for: m.accountId)
        let bytes = (try? await client.downloadAttachments(messageId: m.id,
                                                            partIds: parts.map(\.partId))) ?? [:]
        var out: [ComposeAttachment] = []
        var used = 0
        for p in parts {
            guard let data = bytes[p.partId], used + data.count <= ComposeAttachment.totalByteLimit
            else { continue }
            used += data.count
            let inline = !p.contentId.isEmpty && html.contains("cid:\(p.contentId)")
            out.append(ComposeAttachment(id: inline ? p.contentId : UUID().uuidString + "@spoon.local",
                                         filename: p.filename, mimeType: p.mimeType,
                                         data: data, isInline: inline))
        }
        if out.count < parts.count {
            lastError = "\(parts.count - out.count) attachment(s) couldn't be loaded "
                + "(missing or over \(ComposeAttachment.totalByteLimit / 1_000_000) MB) — they won't be sent."
        }
        return out
    }

    /// Opens the compose sheet pre-filled from an existing Gmail draft.
    /// Sending replaces the draft (it's deleted after successful delivery).
    /// Rebuilds the compose payload for a stored draft — shared by "edit
    /// draft" and by the snapshot that "delete draft" needs to be undoable.
    private func composeDraft(messageId: String, in thread: MailThread) async -> ComposeDraft? {
        let message: Message? = try? await db.writer.read { db in
            try Message.fetchOne(
                db,
                sql: "SELECT * FROM message WHERE accountId = ? AND id = ?",
                arguments: [thread.accountId, messageId])
        }
        guard let m = message, m.isDraft else { return nil }
        // A reply draft carries References; a standalone draft doesn't.
        let isReply = !m.referencesHeader.isEmpty
        let inReplyTo = m.referencesHeader
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .last ?? ""
        var d = ComposeDraft(
            accountId: thread.accountId,
            to: m.toList, cc: m.ccList,
            subject: thread.subject,
            body: m.bodyText ?? MimeParser.stripHTML(m.bodyHTML ?? ""),
            bodyHTML: m.bodyHTML ?? "",
            threadId: isReply ? m.threadId : nil,
            inReplyTo: isReply ? inReplyTo : "",
            references: isReply ? m.referencesHeader : "",
            draftMessageId: m.id,
            localId: LocalDraft.id(forGmailMessage: m.id))
        // Every part comes along — inline images and attached files. Re-saving
        // replaces the Gmail draft with what the composer holds, so a part
        // left behind here is a part deleted on the next autosave or send.
        d.attachments = await attachments(of: m, html: d.bodyHTML)
        return d
    }

    /// The draft as this device holds it, else rebuilt from Gmail's copy. The
    /// message on screen can be a version an autosave has since replaced;
    /// building on that one forked a second draft.
    private func reopenedDraft(messageId: String, in thread: MailThread) async -> ComposeDraft? {
        if let row = await draftPusher.localDraft(accountId: thread.accountId, messageId: messageId),
           let d = composeDraft(from: row) { return d }
        return await composeDraft(messageId: messageId, in: thread)
    }

    private func composeDraft(from row: LocalDraft) -> ComposeDraft? {
        guard let payload = row.decodedPayload else { return nil }
        var d = ComposeDraft(payload: payload, localId: row.id)
        d.gmailDraftId = row.gmailDraftId
        d.draftMessageId = row.draftMessageId
        return d
    }

    /// The reply to `message` already under way, whether it was started on
    /// this device or another one.
    private func unfinishedReply(to message: Message, in thread: MailThread) async -> ComposeDraft? {
        if let row = (try? await db.unfinishedReply(
            accountId: thread.accountId, threadId: thread.id, inReplyTo: message.messageIdHeader)) ?? nil {
            return composeDraft(from: row)
        }
        guard !message.messageIdHeader.isEmpty else { return nil }
        let found: String? = (try? await db.writer.read { db in
            try String.fetchOne(db, sql: """
                SELECT id FROM message
                WHERE accountId = ? AND threadId = ? AND isDraft = 1
                  AND instr(referencesHeader, ?) > 0
                ORDER BY date DESC LIMIT 1
                """, arguments: [thread.accountId, thread.id, message.messageIdHeader])
        }) ?? nil
        guard let found else { return nil }
        return await reopenedDraft(messageId: found, in: thread)
    }

    func editDraft(messageId: String, in thread: MailThread) {
        Task {
            if let d = await reopenedDraft(messageId: messageId, in: thread) { draft = d }
        }
    }

    /// Saves the compose sheet's content to Gmail as a draft. Editing an
    /// existing draft updates it in place; otherwise a new draft is created.
    func saveDraft(_ d: ComposeDraft) {
        Task { await persistDraft(d) }
    }

    // MARK: - Offline

    /// Watches the link and acts on it coming back: queued sends go out (the
    /// outbox has its own observer for that) and drafts typed offline are
    /// pushed to Gmail.
    private func startNetworkWatch() {
        isOnline = NetworkMonitor.shared.isOnline
        networkObserver = NetworkMonitor.shared.observe { [weak self] online in
            Task { @MainActor in
                guard let self else { return }
                self.isOnline = online
                if online {
                    self.flushLocalDrafts()
                } else {
                    // Clear a stale draft-push complaint from before the
                    // drop: the footer now says Offline, which is the true
                    // story.
                    if self.lastError?.hasPrefix("Draft saved on this device") == true {
                        self.lastError = nil
                    }
                }
            }
        }
    }

    /// Pushes every draft Gmail is behind on, oldest first.
    ///
    /// Runs on launch, on the link returning, and after a save that couldn't
    /// reach Gmail. DraftPusher keeps it from doubling a push under way.
    func flushLocalDrafts() {
        guard draftFlush == nil else { return }
        draftFlush = Task { @MainActor in
            defer { draftFlush = nil }
            guard NetworkMonitor.shared.isOnline else { return }
            let pending = (try? await db.localDraftsNeedingPush()) ?? []
            for row in pending {
                // A composer open on this draft pushes its own saves.
                guard !openComposeDraftIds.contains(row.id) else { continue }
                guard row.decodedPayload != nil else {
                    // Undecodable — a payload from a future schema, or a
                    // corrupt row. Leave it on disk rather than lose text,
                    // but stop retrying it every flush.
                    try? await db.recordLocalDraftPushFailure(
                        id: row.id, error: "Draft could not be read")
                    continue
                }
                guard accountStore.accounts.contains(where: { $0.id == row.accountId }) else {
                    continue  // account signed out since; its draft waits
                }
                guard await pushDraft(id: row.id, accountId: row.accountId) != nil else {
                    // Still no good — the next flush (or reconnect) retries.
                    break
                }
            }
            await refreshDraftCount()
        }
    }

    /// Opens the most recently touched draft Gmail hasn't got, so a draft
    /// typed offline can be picked back up — including after a relaunch,
    /// where it exists in no mailbox until the push lands.
    func resumeNewestLocalDraft() {
        Task {
            let rows = (try? await db.allLocalDrafts()) ?? []
            guard let row = rows.first(where: { $0.needsPush }) else {
                flash("No drafts waiting on this device")
                await refreshDraftCount()
                return
            }
            open(localDraft: row)
        }
    }

    /// Opens one named draft from this device — the Drafts row for it.
    func resumeLocalDraft(id: String) {
        Task {
            guard let row = (try? await db.localDraft(id: id)) ?? nil else {
                flash("That draft is no longer on this device")
                await refreshDraftCount()
                return
            }
            open(localDraft: row)
        }
    }

    private func open(localDraft row: LocalDraft) {
        guard let d = composeDraft(from: row) else {
            flash("That draft couldn't be read back")
            return
        }
        draft = d
    }

    /// A row in Drafts that isn't a Gmail thread: opens it rather than
    /// handing it to the reader, which has no messages to show for it.
    /// Returns false for an ordinary thread, which the caller then selects.
    @discardableResult
    func openPendingRow(_ thread: MailThread) -> Bool {
        guard let kind = thread.pendingKind, let sourceId = thread.pendingSourceId else {
            return false
        }
        switch kind {
        case .localDraft:
            resumeLocalDraft(id: sourceId)
        case .queued, .failed:
            editQueuedSend(id: sourceId)
        }
        return true
    }

    /// Stops a queued or failed send and keeps the text as a draft. The
    /// explicit version of tapping the row: cancelling a send should not
    /// also destroy what you wrote, so nothing is discarded here.
    func cancelQueuedSend(id: String) {
        Task {
            guard let item = await outbox.withdraw(id: id) else {
                flash("That message has already gone out")
                outboxSummary = await outbox.summary()
                return
            }
            outboxSummary = await outbox.summary()
            var d = ComposeDraft(
                accountId: item.accountId, to: item.toList, cc: item.ccList,
                bcc: item.bccList, subject: item.subject, body: item.bodyText,
                bodyHTML: item.bodyHTML, attachments: item.attachments,
                quotedText: item.quotedText, quotedHTML: item.quotedHTML,
                threadId: item.threadId, inReplyTo: item.inReplyTo,
                references: item.references, draftMessageId: item.draftMessageId)
            if !item.localDraftId.isEmpty { d.localId = item.localDraftId }
            await persistDraft(d, quiet: true)
            await refreshDraftCount()
            flash("Send cancelled \u{2014} it's a draft now, nothing was lost")
        }
    }

    /// Pulls a queued or failed send back out of the outbox and into the
    /// composer. The message stops being on its way the moment it opens, so
    /// say that plainly — the user asked to look at it, and finding it
    /// editable is the proof it was never lost.
    func editQueuedSend(id: String) {
        Task {
            guard let item = await outbox.withdraw(id: id) else {
                flash("That message has already gone out")
                outboxSummary = await outbox.summary()
                return
            }
            outboxSummary = await outbox.summary()
            var d = ComposeDraft(
                accountId: item.accountId, to: item.toList, cc: item.ccList,
                bcc: item.bccList, subject: item.subject, body: item.bodyText,
                bodyHTML: item.bodyHTML, attachments: item.attachments,
                quotedText: item.quotedText, quotedHTML: item.quotedHTML,
                threadId: item.threadId, inReplyTo: item.inReplyTo,
                references: item.references, draftMessageId: item.draftMessageId)
            if !item.localDraftId.isEmpty { d.localId = item.localDraftId }
            draft = d
            // Out of the queue it is a draft like any other, so it needs the
            // durable copy a draft has.
            await persistDraft(d, quiet: true)
            flash("Taken out of the queue — it's a draft again")
        }
    }

    /// Puts every given-up send back in the queue.
    func retryFailedSends() {
        Task {
            await outbox.retryAllFailed()
            outboxSummary = await outbox.summary()
        }
    }

    func refreshDraftCount() async {
        unsyncedDraftCount = (try? await db.unsyncedLocalDraftCount()) ?? 0
    }

    /// Marks a draft as having a composer open on it, so the background flush
    /// keeps its hands off.
    func beginEditing(localDraftId: String) { openComposeDraftIds.insert(localDraftId) }

    func endEditing(localDraftId: String) {
        openComposeDraftIds.remove(localDraftId)
        // Whatever the composer couldn't get to Gmail is the flush's now.
        flushLocalDrafts()
    }

    // MARK: - Drafts

    /// Saves the composer's content locally, then pushes it to Gmail.
    ///
    /// Local first, always: a write to SQLite can't fail for want of a
    /// network, so the text is safe before anything is attempted over the
    /// wire. Drafts used to go straight to Gmail and nowhere else, which is
    /// why a draft typed offline vanished when the composer closed.
    ///
    /// Returns the Gmail ids once the server has them — the message id
    /// changes on every update, so autosave feeds the result back into the
    /// open composer. nil when the push hasn't happened (offline, or it
    /// failed); the local copy is saved either way. `quiet` skips the toast
    /// and the immediate re-sync (autosave ticks).
    @discardableResult
    func persistDraft(_ d: ComposeDraft, quiet: Bool = false) async -> (draftId: String, messageId: String)? {
        let payload = d.payload
        let savedAt = Date()
        do {
            try await db.saveLocalDraft(id: d.localId, accountId: d.accountId, payload: payload,
                                        gmailDraftId: d.gmailDraftId,
                                        draftMessageId: d.draftMessageId, at: savedAt)
        } catch {
            // The local write is the one that must not fail. If it does, say
            // so loudly — there is no other copy.
            lastError = "Could not save draft locally: \(error.localizedDescription)"
        }
        await refreshDraftCount()

        guard NetworkMonitor.shared.isOnline else {
            if !quiet { flash("Draft saved on this device — it'll go to Gmail when you're back online") }
            return nil
        }
        guard let ids = await pushDraft(id: d.localId, accountId: d.accountId) else {
            if !quiet { flash("Draft saved on this device — Gmail couldn't be reached") }
            return nil
        }
        await refreshDraftCount()
        if !quiet {
            flash("Draft saved")
            syncNow()
        }
        return ids
    }

    /// One attempt to put this content in Gmail's Drafts. nil on any failure;
    /// the caller decides what that means for the local copy.
    private func pushDraft(id: String, accountId: String) async -> (draftId: String, messageId: String)? {
        #if os(iOS)
        // Locking the phone mid-upload used to lose Gmail's answer, and with
        // it the knowledge that the draft is already there.
        let app = UIApplication.shared
        var grace = UIBackgroundTaskIdentifier.invalid
        grace = app.beginBackgroundTask(withName: "Save draft") {
            app.endBackgroundTask(grace)
            grace = .invalid
        }
        defer { if grace != .invalid { app.endBackgroundTask(grace) } }
        #endif
        do {
            let ids = try await draftPusher.push(id: id)
            // Brings the new version into the list in place of the old one.
            if ids != nil, !openComposeDraftIds.contains(id) { syncNow() }
            return ids
        } catch {
            try? await db.recordLocalDraftPushFailure(
                id: id, error: error.localizedDescription)
            // Offline is not an error the user needs told about — the footer
            // already says so, and the draft is safe locally.
            //
            // Nor is a permanent one a loss: the local write above already
            // happened and the row still needs pushing, so it goes to Gmail
            // on the next flush. "Save draft failed" read as the text being
            // gone — which is exactly what a captive portal's 404, or any
            // 4xx from something that isn't Gmail, used to announce. Lead
            // with the copy that is safe, and keep the two cases that the
            // user can actually act on named.
            if SendFailure.disposition(for: error) == .permanent {
                let mail = error as? MailError
                if mail?.isAuthFailure == true {
                    lastError = "Draft saved on this device — \(accountEmail(accountId)) needs signing in again before it reaches Gmail"
                } else if case .notConfigured? = mail {
                    lastError = "Draft saved on this device — \(error.localizedDescription)"
                } else {
                    lastError = "Draft saved on this device — Gmail wouldn't take a copy: \(error.localizedDescription)"
                }
            }
            return nil
        }
    }

    /// Deletes a Gmail draft (server first, then the local cache row).
    func deleteDraft(messageId: String, in thread: MailThread) {
        // Snapshot the content before it's gone. Undo re-creates it as a new
        // draft — the old Gmail draft id dies with the server-side delete, so
        // clear it or the restore would try to update a draft that isn't there.
        Task {
            var snapshot = await composeDraft(messageId: messageId, in: thread)
            snapshot?.draftMessageId = ""
            // The local copy goes whatever Gmail says: the user discarded
            // this draft, so it must not come back on the next flush.
            let row = await draftPusher.localDraft(accountId: thread.accountId, messageId: messageId)
            try? await db.deleteLocalDraft(id: row?.id ?? LocalDraft.id(forGmailMessage: messageId))
            await refreshDraftCount()
            do {
                let client = accountStore.client(for: thread.accountId)
                // An autosave may have replaced the version on screen.
                if let live = row?.draftMessageId, !live.isEmpty, live != messageId {
                    try await client.deleteDraft(messageId: live)
                    try? await db.purgeDraft(accountId: thread.accountId, messageId: live)
                }
                try await client.deleteDraft(messageId: messageId)
                try? await db.purgeDraft(accountId: thread.accountId, messageId: messageId)
                if let snapshot = snapshot {
                    pushUndo("Delete Draft") { [weak self] in self?.saveDraft(snapshot) }
                }
                flash("Draft deleted")
                syncNow()
            } catch {
                lastError = "Delete draft failed: \(error.localizedDescription)"
            }
        }
    }

    /// Wraps the replied-to message's HTML in a standard attribution +
    /// blockquote so its formatting survives in the outgoing mail.
    private func replyQuoteHTML(_ m: Message) -> String? {
        guard let html = m.bodyHTML, !html.isEmpty else { return nil }
        let date = m.date.formatted(date: .abbreviated, time: .shortened)
        let attribution = ThreadHTML.escape("On \(date), \(m.fromName) <\(m.fromEmail)> wrote:")
        return "<div style=\"color:#555;font-size:12px;margin-top:12px\">\(attribution)</div>"
            + "<blockquote class=\"gmail_quote\" type=\"cite\" style=\"border-left:2px solid #ccc;margin:6px 0 0;padding-left:10px\">\(html)</blockquote>"
    }

    /// Drafts last: a reply answers the newest real message, not your own
    /// half-written answer to it.
    private func lastMessage(in thread: MailThread) -> Message? {
        try? db.writer.read { db in
            try Message.fetchOne(
                db,
                sql: "SELECT * FROM message WHERE accountId = ? AND threadId = ? ORDER BY isDraft, date DESC LIMIT 1",
                arguments: [thread.accountId, thread.id])
        }
    }

    private func quote(_ m: Message) -> String {
        let text = m.bodyText ?? MimeParser.stripHTML(m.bodyHTML ?? "")
        let quoted = text.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
        let date = m.date.formatted(date: .abbreviated, time: .shortened)
        return "On \(date), \(m.fromName) <\(m.fromEmail)> wrote:\n\(quoted)"
    }

    /// Async, and off the `message` table: the old LIKE-scan over every
    /// message took 144ms per keystroke on the main thread. `contact` holds
    /// one row per sender and is kept current as mail is stored.
    func suggestContacts(_ query: String) async -> [(name: String, email: String)] {
        let rows = (try? await db.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT name, email FROM contact
                WHERE email LIKE ? OR name LIKE ?
                ORDER BY lastSeen DESC LIMIT 5
                """, arguments: ["%\(query)%", "%\(query)%"])
        }) ?? []
        return rows.map { ($0["name"] ?? "", $0["email"] ?? "") }
    }

    // MARK: - Send / undo send / send later

    /// Every address the user sends to becomes an autocomplete candidate,
    /// so a first-time recipient completes on the next compose. Runs at
    /// schedule time — an undone send still recorded deliberate typing. A
    /// bare typed address carries no display name, so an existing name is
    /// kept rather than clobbered with the address's local part.
    private func rememberRecipients(_ draft: ComposeDraft) {
        let now = Date()
        let raws = [draft.to, draft.cc, draft.bcc]
            .flatMap { $0.components(separatedBy: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        Task {
            try? await db.writer.write { db in
                for raw in raws {
                    let (name, email) = MimeParser.parseAddress(raw)
                    guard email.contains("@") else { continue }
                    try db.execute(sql: """
                        INSERT INTO contact (email, name, lastSeen) VALUES (?, ?, ?)
                        ON CONFLICT(email) DO UPDATE SET
                            name = CASE WHEN ? THEN excluded.name ELSE contact.name END,
                            lastSeen = MAX(contact.lastSeen, excluded.lastSeen)
                        """,
                        arguments: [email.lowercased(), name, now, raw.contains("<")])
                }
            }
        }
    }

    func send(draft: ComposeDraft, at date: Date?) {
        rememberRecipients(draft)
        let sendAt = date ?? Date().addingTimeInterval(Self.undoWindow)
        let item = OutboxItem(
            accountId: draft.accountId, threadId: draft.threadId,
            toList: draft.to, ccList: draft.cc, bccList: draft.bcc,
            subject: draft.subject, bodyText: draft.body, bodyHTML: draft.bodyHTML,
            quotedText: draft.quotedText, quotedHTML: draft.quotedHTML,
            attachments: draft.attachments,
            inReplyTo: draft.inReplyTo, references: draft.references,
            draftMessageId: draft.draftMessageId,
            localDraftId: draft.localId,
            sendAt: sendAt)
        Task {
            do {
                try await outbox.schedule(item)
                outboxSummary = await outbox.summary()
                if date == nil {
                    undoToast = (item.id, sendAt, draft)
                    // Offline the message is in the queue, not on its way —
                    // say so, or the undo toast reads as "sent". (A link the
                    // monitor calls up but that can't reach Gmail looks like
                    // a normal send from here; the first failed attempt is
                    // what corrects it — see sendIsStillQueued.)
                    if !NetworkMonitor.shared.isOnline {
                        flash("Queued — it'll send when you're back online")
                    }
                } else {
                    syncStatus = "Scheduled for \(sendAt.formatted(date: .abbreviated, time: .shortened))"
                    Task {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        if syncStatus?.hasPrefix("Scheduled") == true { syncStatus = nil }
                    }
                }
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    /// Nudges the outbox: anything waiting on the network is due now.
    ///
    /// Called when a sync proves the link works and when the app comes back
    /// to the foreground — the two moments a user expects the queue to move
    /// and the path monitor has nothing to say.
    func wakeOutbox() {
        Task { await outbox.linkProvenWorking() }
    }

    /// An attempt on a queued send failed and the message went back to
    /// waiting.
    ///
    /// This is the weak-link case the offline check in `send` can't catch: on
    /// a train with a satisfied path and no usable one, the user got the
    /// ordinary undo toast, which reads as sent, and then nothing — the
    /// message was in the outbox, which is neither Sent nor Drafts. So say
    /// where it is. It is not an error (`lastError` would be wrong: nothing
    /// is lost and there is nothing to do), and the footer's count carries it
    /// once this line fades.
    private func sendIsStillQueued(_ retry: OutboxRetry) {
        guard !retry.offline else { return }   // the footer already says Offline
        flash("Still queued — waiting for a better connection")
    }

    // MARK: - Unsubscribe / block / attachments

    /// Opens the unsubscribe sheet and fires the unsubscribe right away
    /// (progress → result, no confirmation). The thread is archived once the
    /// unsubscribe actually lands.
    func beginUnsubscribe(_ thread: MailThread) {
        guard let m = lastMessage(in: thread),
              let links = Unsubscriber.parse(header: m.listUnsubscribe,
                                             postHeader: m.listUnsubscribePost) else {
            lastError = "No unsubscribe information in this message."
            return
        }
        unsubscribe = UnsubscribeSession(thread: thread,
                                         sender: m.fromEmail.isEmpty ? thread.participants : m.fromEmail,
                                         links: links,
                                         stage: .working)
        confirmUnsubscribe()
    }

    /// Runs (or retries) the unsubscribe for the open session.
    func confirmUnsubscribe() {
        guard let session = unsubscribe else { return }
        setUnsubscribeStage(.working, for: session.id)
        Task {
            do {
                switch try await Unsubscriber.perform(session.links) {
                case .oneClickDone:
                    archiveAfterUnsubscribe(session,
                                            flashText: "Unsubscribed from \(session.sender). Conversation archived.")
                case .openedBrowser(let url):
                    #if os(macOS)
                    NSWorkspace.shared.open(url)
                    #else
                    await UIApplication.shared.open(url)
                    #endif
                    setUnsubscribeStage(.browserPending(url), for: session.id)
                case .sendEmail(let to, let subject):
                    let item = OutboxItem(
                        accountId: session.thread.accountId, threadId: nil,
                        toList: to, ccList: "", bccList: "",
                        subject: subject, bodyText: "unsubscribe",
                        sendAt: Date())
                    try await outbox.schedule(item)
                    archiveAfterUnsubscribe(session,
                                            flashText: "Unsubscribe request emailed to \(to). Conversation archived.")
                }
            } catch {
                setUnsubscribeStage(.failed(error.localizedDescription), for: session.id)
            }
        }
    }

    /// The web form can't report back, so the user confirms it finished.
    func finishUnsubscribeFromBrowser() {
        guard let session = unsubscribe else { return }
        archiveAfterUnsubscribe(session, flashText: "Conversation archived.")
    }

    /// A landed unsubscribe archives the way the `e` key does: the row leaves
    /// the list, the reader advances to the neighboring email, and the sheet
    /// closes with a flash instead of waiting on a "Done" click.
    private func archiveAfterUnsubscribe(_ session: UnsubscribeSession, flashText: String) {
        let thread = session.thread
        let threads = activeList?.threads ?? []
        advanceReader(past: thread, in: threads)
        archive(thread)
        unsubscribe = nil
        flash(flashText)
    }

    /// Slides the reader to the neighbor of a thread that is about to leave
    /// the list. Call it BEFORE the archive: the row's collapse animation
    /// (`hideEverywhere`) followed by this animated selection change in the
    /// same event made SwiftUI drop the reader's update about one time in
    /// three — the list moved on and the reader kept the archived email.
    /// Selection first, collapse second, and it never does.
    private func advanceReader(past thread: MailThread, in threads: [MailThread]) {
        guard selectedThread?.key == thread.key,
              let idx = threads.firstIndex(where: { $0.key == thread.key }) else { return }
        if idx + 1 < threads.count {
            readerSlideForward = true
            withAnimation(CWT.nav) { selectedThread = threads[idx + 1] }
        } else if idx > 0 {
            readerSlideForward = false
            withAnimation(CWT.nav) { selectedThread = threads[idx - 1] }
        } else {
            withAnimation(CWT.nav) { selectedThread = nil }
        }
    }

    func dismissUnsubscribe() {
        if case .done(let text)? = unsubscribe?.stage { flash(text) }
        unsubscribe = nil
    }

    private func setUnsubscribeStage(_ stage: UnsubscribeStage, for id: UUID) {
        guard var session = unsubscribe, session.id == id else { return }
        session.stage = stage
        unsubscribe = session
    }

    func block(_ thread: MailThread, wholeDomain: Bool) {
        let threads = activeList?.threads ?? []
        // Block whoever wrote to you, not your own last reply in the thread.
        let me = accountEmail(thread.accountId).lowercased()
        let sender = (try? db.writer.read { db in
            try String.fetchOne(db, sql: """
                SELECT fromEmail FROM message WHERE accountId = ? AND threadId = ?
                ORDER BY (lower(fromEmail) = ?), date DESC LIMIT 1
                """, arguments: [thread.accountId, thread.id, me])
        }) ?? nil
        guard let email = sender?.lowercased(), email != me else {
            flash("Only your own messages in this thread — nothing to block")
            return
        }
        let pattern = wholeDomain ? String(email.split(separator: "@").last ?? "") : email
        guard !pattern.isEmpty else { return }
        // Archive and move on now; the rule's sweep of every message takes
        // seconds on a big mailbox and must not hold the email on screen.
        advanceReader(past: thread, in: threads)
        ThreadListModel.hideEverywhere(thread.key)
        let ref = ThreadRef(accountId: thread.accountId, threadId: thread.id)
        Task {
            await syncEngine.archive(accountId: thread.accountId, threadId: thread.id)
            do {
                let (rule, swept) = try await syncEngine.addBlock(
                    pattern: pattern, kind: wholeDomain ? "domain" : "email")
                let archived = [ref] + swept.filter { $0 != ref }
                // Undo drops the rule *and* returns everything it swept out.
                pushUndo("Block \(pattern)") { [weak self] in
                    guard let self else { return }
                    ThreadListModel.unhideEverywhere(thread.key)
                    Task {
                        await self.syncEngine.removeBlock(rule)
                        for ref in archived {
                            await self.syncEngine.unarchive(accountId: ref.accountId,
                                                            threadId: ref.threadId,
                                                            restoreOpen: false)
                        }
                    }
                }
                flash("Blocked \(pattern) — matching mail auto-archives")
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    /// Blocks a typed address ("spam@foo.com") or domain ("foo.com" or
    /// "@foo.com") from the Manage Blocked sheet. Returns the stored rule,
    /// or nil when the input isn't an address or domain.
    func block(typed raw: String) async -> BlockRule? {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if p.hasPrefix("@") { p.removeFirst() }
        let parts = p.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.allSatisfy({ !$0.isEmpty }),
              let host = parts.last, host.contains("."), !p.contains(where: \.isWhitespace)
        else { flash("Enter an address like name@example.com or a domain like example.com"); return nil }
        let kind = parts.count == 2 ? "email" : "domain"
        do {
            let (rule, swept) = try await syncEngine.addBlock(pattern: p, kind: kind)
            pushUndo("Block \(p)") { [weak self] in
                guard let self else { return }
                Task {
                    await self.syncEngine.removeBlock(rule)
                    for ref in swept {
                        await self.syncEngine.unarchive(accountId: ref.accountId,
                                                        threadId: ref.threadId, restoreOpen: false)
                    }
                }
            }
            flash("Blocked \(p) — matching mail auto-archives")
            return rule
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func loadBlockRules() async -> [BlockRule] {
        await syncEngine.allBlocks()
    }

    func unblock(_ rule: BlockRule) {
        pushUndo("Unblock \(rule.pattern)") { [weak self] in
            guard let self else { return }
            Task { try? await self.syncEngine.addBlock(pattern: rule.pattern, kind: rule.kind) }
        }
        Task { await syncEngine.removeBlock(rule) }
    }

    #if os(macOS)
    /// Writes into ~/Downloads under the attachment's own name. A file already
    /// there with the same bytes is reused, so clicking an attachment twice
    /// doesn't pile up name-1, name-2 copies; a different file of that name
    /// gets a numeric suffix.
    private func saveToDownloads(_ data: Data, filename: String) throws -> URL {
        // The sender picks the name: keep only its last component so
        // "../../x" can't land outside Downloads.
        var name = (filename as NSString).lastPathComponent
        if name.isEmpty || name == "." || name == ".." || name == "/" { name = "attachment" }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        var url = downloads.appendingPathComponent(name)
        var n = 1
        while FileManager.default.fileExists(atPath: url.path) {
            if (try? Data(contentsOf: url, options: .mappedIfSafe)) == data { return url }
            url = downloads.appendingPathComponent("\(base)-\(n)\(ext.isEmpty ? "" : "." + ext)")
            n += 1
        }
        try data.write(to: url)
        return url
    }
    #endif

    /// Mac: saves to Downloads and opens Quick Look on that copy. iOS has no
    /// user-visible Downloads, so it previews from a per-attachment temp dir
    /// (keeps the real filename, so Quick Look picks the right viewer).
    func preview(_ attachment: Attachment) {
        Task {
            flash("Opening \(attachment.filename)…")
            do {
                let client = accountStore.client(for: attachment.accountId)
                let data = try await client.downloadAttachment(
                    messageId: attachment.messageId, partId: attachment.partId)
                #if os(macOS)
                let url = try saveToDownloads(data, filename: attachment.filename)
                #else
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("preview-\(attachment.messageId)-\(attachment.partId)", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let url = dir.appendingPathComponent(attachment.filename)
                try data.write(to: url)
                #endif
                syncStatus = nil
                previewURL = url
            } catch {
                lastError = "Preview failed: \(error.localizedDescription)"
            }
        }
    }

    func download(_ attachment: Attachment) {
        Task {
            flash("Downloading \(attachment.filename)…")
            do {
                let client = accountStore.client(for: attachment.accountId)
                let data = try await client.downloadAttachment(
                    messageId: attachment.messageId, partId: attachment.partId)
                #if os(macOS)
                let url = try saveToDownloads(data, filename: attachment.filename)
                flash("Saved \(url.lastPathComponent) to Downloads")
                NSWorkspace.shared.activateFileViewerSelecting([url])
                #else
                // The sandbox has no user-visible Downloads folder — the old
                // write threw and, had it landed, nothing could browse to it.
                // Stage under a unique temp dir (keeps the real filename) and
                // hand the file to the share sheet: Save to Files, AirDrop,
                // open in another app.
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("attachment-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let url = dir.appendingPathComponent(attachment.filename)
                try data.write(to: url)
                syncStatus = nil
                share(url: url)
                #endif
            } catch {
                lastError = "Download failed: \(error.localizedDescription)"
            }
        }
    }

    #if os(iOS)
    /// Presents the system share sheet on whatever is frontmost — the reader,
    /// or a sheet above it.
    private func share(url: URL) {
        guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
              let root = scene.keyWindow?.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        // iPad requires an anchor for its popover
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY,
                                    width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        top.present(sheet, animated: true)
    }
    #endif

    /// Transient status-bar message.
    private func flash(_ text: String) {
        syncStatus = text
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if syncStatus == text { syncStatus = nil }
        }
    }

    /// Pulls server-side search results into the local cache; the live FTS
    /// observation then picks them up automatically.
    func serverSearch(_ query: String) {
        Task {
            syncStatus = "Searching Gmail…"
            for account in accountStore.accounts {
                let client = accountStore.client(for: account.id)
                if let ids = try? await client.searchMessageIds(q: query, maxResults: 25) {
                    let threadIds = Array(Set(ids.map(\.threadId)))
                    await syncEngine.fetchAndStoreThreads(accountId: account.id, threadIds: threadIds)
                }
            }
            syncStatus = nil
        }
    }

    /// A send just landed. Pull that one thread straight in so the message
    /// shows up in the conversation now, rather than whenever the next
    /// history sync happens to run.
    /// Clicking a new-mail banner brings the app forward on that thread.
    func openThread(accountId: String, threadId: String) {
        #if os(macOS)
        NSApplication.shared.activate(ignoringOtherApps: true)
        #endif
        guard let thread = try? db.writer.read({ db in
            try MailThread.fetchOne(db, sql: "SELECT * FROM thread WHERE accountId = ? AND id = ?",
                                    arguments: [accountId, threadId])
        }) else { return }
        open(thread, in: mailbox ?? .unified)
    }

    // MARK: - Navigation

    /// Every mailbox change funnels through here so it animates. The canvas
    /// derives all its choreography from `mailbox` — which columns shove
    /// where — so one animated assignment is the whole trick. `thread`, when
    /// given, arrives already selected (a drill-in from a column row, or a
    /// widget tap).
    func navigate(to box: MailboxFilter?, selecting thread: MailThread? = nil) {
        guard box != mailbox else {
            if let thread { select(thread) }
            return
        }
        readerSlideForward = true
        if box == nil { activeList = nil }
        withAnimation(CWT.nav) {
            mailbox = box
            selectedThread = thread
        }
    }

    /// Animated selection change: the reader slides the way you moved,
    /// judged from where the two threads sit in the visible list.
    func select(_ thread: MailThread?) {
        if let thread, openPendingRow(thread) { return }
        let threads = activeList?.threads ?? []
        if let sel = selectedThread, let new = thread,
           let a = threads.firstIndex(where: { $0.key == sel.key }),
           let b = threads.firstIndex(where: { $0.key == new.key }) {
            readerSlideForward = b >= a
        } else {
            readerSlideForward = true
        }
        withAnimation(CWT.nav) { selectedThread = thread }
    }

    /// Open one thread full-width in a given mailbox. From the board this is a
    /// drill-in: the column you clicked becomes the window, and Escape brings
    /// the board back.
    func open(_ thread: MailThread, in filter: MailboxFilter) {
        navigate(to: filter, selecting: thread)
    }

    /// Straight back to the board from wherever you are — reading an email
    /// included. The reader closes and the columns slide home in one motion.
    func escape() {
        if mailbox != nil { navigate(to: nil) }
    }

    private func didSend(accountId: String, threadId: String) {
        Task {
            await syncEngine.fetchAndStoreThreads(accountId: accountId, threadIds: [threadId])
            syncNow()
        }
    }

    func undoSend() {
        guard let toast = undoToast else { return }
        undoToast = nil
        Task {
            let cancelled = await outbox.cancel(id: toast.id)
            if !cancelled {
                lastError = "Too late — the message was already sent."
            } else if draft == nil {
                draft = toast.draft
            }
        }
    }
}
