import SwiftUI
import QuickLook
import MailCore

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    /// Lives on the model now (navigation reads it to pick slide directions);
    /// observed here so rail reorders still re-render the sidebar and board.
    @ObservedObject private var order = AppModel.shared.order
    @AppStorage("sidebarExpanded") private var sidebarExpanded = false
    /// Native split-view collapse (toolbar chevron / drag-to-hide),
    /// remembered across launches.
    @AppStorage("sidebarHidden") private var sidebarHidden = false
    @State private var columns = NavigationSplitViewVisibility.automatic
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    #if os(macOS)
    @State private var keyMonitor: Any?
    @State private var clickMonitor: Any?
    #else
    /// The phone opens on the mail itself (the pager lands on Unified);
    /// the rail stays one back-swipe away.
    @State private var compactColumn = NavigationSplitViewColumn.detail
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Width of the list half when the reader sits beside it; nil when the
    /// reader is pushed over the list instead.
    @State private var splitWidth: CGFloat?
    #endif

    var body: some View {
        Group {
            #if os(macOS)
            // One split view for every mode, so board↔mailbox is a view swap
            // inside a stable detail column — which is what lets it animate —
            // rather than a rebuild of the whole window chrome.
            NavigationSplitView(columnVisibility: $columns) {
                sidebar
            } detail: {
                mailCanvas
            }
            #else
            // No board on the phone — nine columns don't fit. One mailbox at a
            // time, swiped between, with the rail still a swipe further left.
            HStack(spacing: 0) {
                NavigationSplitView(preferredCompactColumn: $compactColumn) {
                    sidebar
                } detail: {
                    // The stack is what pushes the reader when there's no
                    // room for it alongside.
                    NavigationStack {
                        MailboxPager(order: order, split: splitWidth != nil)
                    }
                }
                // Half an unfolded Duo is a phone: it keeps the phone's
                // one-column navigation, rail a back-swipe away.
                .environment(\.horizontalSizeClass, splitWidth == nil ? sizeClass : .compact)
                .frame(width: splitWidth)
                if splitWidth != nil {
                    Hairline(axis: .vertical)
                    SplitReader()
                }
            }
            // Landscape with room for two phone-width panes — an unfolded
            // iPhone Duo, an iPad on its side: the list keeps the left half,
            // the reader takes the right. Measured on the whole window so the
            // seam lands on the Duo's hinge whatever the safe areas (or the
            // keyboard) are doing.
            .onGeometryChange(for: CGFloat?.self) { geo in
                let inset = geo.safeAreaInsets
                let width = geo.size.width + inset.leading + inset.trailing
                let height = geo.size.height + inset.top + inset.bottom
                // 600 tall keeps an ordinary phone on its side (440 at most)
                // on the one-pane layout.
                return width >= 700 && width > height && height >= 600
                    ? (width / 2 - inset.leading).rounded() : nil
            } action: { splitWidth = $0 }
            #endif
        }
        .safeAreaInset(edge: .top, spacing: 0) { reauthBanner }
        .railHoverLabel()
        .cwtChrome()
        .onAppear {
            installKeyMonitor()
            model.startBackfillIfNeeded()
            #if os(macOS)
            columns = desiredColumns
            #endif
        }
        // macOS only: the phone's pages each hold their own list, and this
        // would restart a query on every swipe.
        #if os(macOS)
        .onChange(of: model.mailbox) {
            // Each mailbox pane starts its own search from scratch; the pane
            // itself (keyed by mailbox) handles observing its list.
            searchText = ""
        }
        .onChange(of: columns) {
            // The user dragged or toggled the sidebar — remember their choice.
            sidebarHidden = (columns == .detailOnly)
        }
        .onChange(of: model.focusSearchRequest) {
            // ⌘F on the board opens Unified, and that search field doesn't
            // exist yet on this pass of the run loop — focus it on the next.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 60_000_000)
                searchFocused = true
            }
        }
        #endif
        .composeWindow()
        .quickLookPreview($model.previewURL)
        #if !os(macOS)
        .sheet(item: $model.draft) { draft in
            ComposeView(draft: draft)
                .environmentObject(model)
                .cwtChrome()
        }
        #endif
        .sheet(isPresented: $model.showBlocked) {
            BlockedListView()
                .environmentObject(model)
                .cwtChrome()
        }
        .sheet(isPresented: $model.showClientSetup) {
            ClientSetupSheet()
                .environmentObject(model)
                .cwtChrome()
        }
        // Fresh install: nothing behind this is useful until an account exists.
        .overlay {
            WelcomeView(store: model.accountStore, addAccount: model.addAccount)
        }
        .sheet(item: $model.unsubscribe) { session in
            UnsubscribeSheet(session: session)
                .environmentObject(model)
                .cwtChrome()
        }
        // Flat scrim behind the palette — the system's one translucency.
        .overlay {
            if model.showPalette {
                Rectangle()
                    .fill(CWT.scrim)
                    .ignoresSafeArea()
                    .onTapGesture { model.showPalette = false }
                    .zIndex(9)
            }
        }
        .overlay(alignment: .top) {
            if model.showPalette {
                CommandPalette(actions: paletteActions, isPresented: $model.showPalette)
                    .padding(.top, 80)
                    .zIndex(10)
            }
        }
        .background {
            Button("") { model.showPalette.toggle() }
                .keyboardShortcut("k", modifiers: .command)
                .hidden()
        }
        .overlay(alignment: .bottom) {
            if let toast = model.undoToast {
                UndoToast(until: toast.until, queued: !model.isOnline) {
                    model.undoSend()
                } expired: {
                    model.undoToast = nil
                }
                .padding(.bottom, 16)
            }
        }
        // Widget taps: spoon://mailbox/<name> or spoon://thread/<account>/<id>.
        .onOpenURL { url in
            if url.scheme?.lowercased() == "mailto" { return model.compose(mailto: url) }
            guard url.scheme == SpoonURL.scheme else { return }
            let parts = url.pathComponents.filter { $0 != "/" }
            switch url.host {
            case "mailbox":
                model.navigate(to: .unified)
            case "thread" where parts.count == 2:
                model.navigate(to: .unified)
                model.openThread(accountId: parts[0], threadId: parts[1])
            default:
                break
            }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active {
                model.syncNow()
                model.startBackfillIfNeeded()
                // Coming back to the app is the other moment a queued send is
                // expected to move, backoff or no backoff.
                model.wakeOutbox()
            }
            #if os(iOS)
            // Arm the next wake-up on the way out; iOS only honours a request
            // that exists before the app is suspended.
            if scenePhase == .background { BackgroundRefresh.schedule() }
            #endif
        }
        .alert("Error", isPresented: Binding(
            get: { model.lastError != nil },
            set: { if !$0 { model.lastError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.lastError ?? "")
        }
        .alert("New Label", isPresented: Binding(
            get: { model.newLabelPrompt != nil },
            set: { if !$0 { model.newLabelPrompt = nil } }
        )) {
            TextField("Label name", text: $model.newLabelName)
            Button("Cancel", role: .cancel) { model.newLabelPrompt = nil }
            Button(model.newLabelPrompt?.move == true ? "Create & Move" : "Create & Apply") {
                model.createLabelFromPrompt()
            }
        } message: {
            Text("Created in Gmail for \(model.accountStore.accounts.first { $0.id == model.newLabelPrompt?.thread.accountId }?.email ?? "this account").")
        }
    }

    /// Stays up until the account is reconnected — a dead token otherwise
    /// only showed as a rail badge and a status line that cleared itself.
    @ViewBuilder private var reauthBanner: some View {
        let dead = model.accountStore.accounts.filter { model.accountStore.needsReauth.contains($0.id) }
        if !dead.isEmpty {
            VStack(spacing: 0) {
                ForEach(dead) { account in
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(CWT.orange)
                        Text("Google signed out \(account.email) — mail isn't syncing or sending.")
                            .lineLimit(2)
                        Spacer(minLength: 8)
                        Button("Reconnect") { model.reconnect(account) }
                            .buttonStyle(.textAction(CWT.ink))
                    }
                    .font(CWT.caption)
                    .foregroundStyle(CWT.ink)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(CWT.paperWarm)
                    Hairline()
                }
            }
        }
    }

    #if os(macOS)
    private var desiredColumns: NavigationSplitViewVisibility {
        sidebarHidden ? .detailOnly : .all
    }

    /// The one canvas right of the rail: the board of columns, which is also
    /// the mailbox view — focusing a column shoves the others aside to make
    /// room for the reader, so navigation is furniture moving, not screens
    /// swapping. All the choreography lives in BoardView.
    private var mailCanvas: some View {
        BoardView(order: order,
                  searchText: $searchText,
                  searchFocused: $searchFocused)
            .clipped()
    }
    #endif

    /// Single-key triage shortcuts, active no matter what has focus (thread
    /// list, message web view) — but never while typing: text fields, the
    /// compose sheet, and the command palette all pass through untouched.
    private func installKeyMonitor() {
        #if os(macOS)
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handleGlobalKey(event) ? nil : event
        }
        // The toolbar search field holds first responder through clicks in
        // the list and the reader's web view, so the caret stays blinking up
        // there and every keystroke keeps typing into it. A click anywhere
        // outside the field lets go of the keyboard — the results stay, so
        // the click can land on one of them; the click itself still goes
        // through.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            releaseSearchIfClickedOutside(event)
            return event
        }
        #endif
    }

    #if os(macOS)
    private func releaseSearchIfClickedOutside(_ event: NSEvent) {
        // The clicked window, not the key one: a click that brings the inbox
        // back from behind the composer arrives before it becomes key.
        guard let field = focusedSearchField(in: event.window) else { return }
        let inField = field.convert(field.bounds, to: nil).contains(event.locationInWindow)
        guard !inField else { return }
        // Keyboard only: clearing the text here would swap the filtered list
        // for the mailbox under the pointer, and the row being clicked would
        // vanish before it could be selected. Escape still clears.
        searchFocused = false
        field.window?.makeFirstResponder(nil)
    }

    /// The toolbar search field, if it's the one holding the keyboard.
    private func focusedSearchField(in window: NSWindow? = NSApp.keyWindow) -> NSSearchField? {
        guard let window,
              let editor = window.firstResponder as? NSTextView,
              let field = editor.delegate as? NSSearchField,
              field.window === window else { return nil }
        return field
    }

    /// Clears the search and lets go of the field. Both halves matter: the
    /// binding alone leaves the caret in the field, and everything typed
    /// afterwards — j, k, e — lands there instead of in the shortcuts.
    private func endSearch() {
        searchText = ""
        searchFocused = false
        NSApp.keyWindow?.makeFirstResponder(nil)
    }
    #endif

    #if os(macOS)
    private func handleGlobalKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
        // The composer lives in its own window on the Mac; a draft being
        // open must not freeze the inbox window's shortcuts behind it.
        guard !ComposeWindowHost.shared.owns(event.window),
              !model.showPalette, !model.showBlocked,
              model.unsubscribe == nil else { return false }
        // Escape: a search in progress ends first (text cleared, field let
        // go, so single-key shortcuts work again); the next press backs out
        // toward the board. This is the one place Escape beats the text
        // editors below to the keystroke.
        if event.keyCode == 53 {
            if !searchText.isEmpty || focusedSearchField() != nil {
                endSearch()
                return true
            }
            guard model.mailbox != nil else { return false }
            model.escape()
            return true
        }
        // Field editors (search box, any text input) own their keystrokes.
        if let responder = NSApp.keyWindow?.firstResponder,
           responder is NSTextView || responder is NSTextField {
            return false
        }
        if event.charactersIgnoringModifiers == "c" {
            model.compose()
            return true
        }
        // Arrow keys: up/down walk the focused column's list (same as j/k),
        // left/right hop the focus to the neighboring column — and from the
        // board home they step into the strip at its near end.
        switch event.keyCode {
        case 126: // up
            guard model.mailbox != nil else { return false }
            model.selectPrevious(in: model.activeList?.threads ?? [])
            return true
        case 125: // down
            guard model.mailbox != nil else { return false }
            model.selectNext(in: model.activeList?.threads ?? [])
            return true
        case 123: // left
            model.focusColumn(offset: -1)
            return true
        case 124: // right
            model.focusColumn(offset: 1)
            return true
        default:
            break
        }
        // With the reader up, the open email owns the keys. Otherwise the
        // row under the pointer is the target, so hover-then-keystroke
        // triages without a click — including on the board, whose columns
        // have no selection of their own.
        let hovered = model.selectedThread == nil ? model.hoveredThread : nil
        guard model.mailbox != nil || hovered != nil else { return false }
        let threads = model.activeList?.threads ?? []
        let target = model.selectedThread ?? hovered
        switch event.charactersIgnoringModifiers {
        case "j": guard model.mailbox != nil else { return false }
                  model.selectNext(in: threads)
        case "k": guard model.mailbox != nil else { return false }
                  model.selectPrevious(in: threads)
        case "e": guard let t = target else { return false }
                  // Archiving the selection advances it to the next row; keep
                  // that behavior when the pointer happens to sit on the
                  // selected row.
                  if hovered == nil || hovered?.key == model.selectedThread?.key {
                      model.archiveSelected(in: threads)
                  } else {
                      model.archive(t)
                  }
        case "u": guard let t = target else { return false }
                  model.markRead(t, read: t.isUnread)
        case "s": guard let t = target else { return false }
                  model.toggleStar(t)
        case "o": guard let t = target else { return false }
                  model.toggleOpen(t)
        case "r": guard let t = target else { return false }
                  model.reply(to: t, all: false)
        case "a": guard let t = target else { return false }
                  model.reply(to: t, all: true)
        case "f": guard let t = target else { return false }
                  model.forward(t)
        default: return false
        }
        return true
    }
    #endif

    private var paletteActions: [PaletteAction] {
        var actions: [PaletteAction] = []
        if let t = model.selectedThread {
            if model.mailbox == .spam {
                actions.append(PaletteAction("Not Spam", systemImage: "checkmark.shield") {
                    model.notSpam(t)
                })
            }
            actions.append(PaletteAction("Archive", systemImage: "archivebox", shortcut: "E") {
                model.archiveSelected(in: model.activeList?.threads ?? [])
            })
            actions.append(PaletteAction("Reply", systemImage: "arrowshape.turn.up.left", shortcut: "R") {
                model.reply(to: t, all: false)
            })
            actions.append(PaletteAction("Reply All", systemImage: "arrowshape.turn.up.left.2", shortcut: "A") {
                model.reply(to: t, all: true)
            })
            actions.append(PaletteAction("Forward", systemImage: "arrowshape.turn.up.right", shortcut: "F") {
                model.forward(t)
            })
            actions.append(PaletteAction(t.isUnread ? "Mark Read" : "Mark Unread",
                                         systemImage: "envelope.badge", shortcut: "U") {
                model.markRead(t, read: t.isUnread)
            })
            actions.append(PaletteAction(t.isStarred ? "Unstar" : "Star",
                                         systemImage: "star", shortcut: "S") {
                model.toggleStar(t)
            })
            actions.append(PaletteAction(t.isOpen ? "Remove from Open" : "Mark Open",
                                         systemImage: "clock", shortcut: "O") {
                model.toggleOpen(t)
            })
        }
        actions.append(PaletteAction("Compose", systemImage: "square.and.pencil", shortcut: "C") {
            model.compose()
        })
        actions.append(PaletteAction("Sync Now", systemImage: "arrow.clockwise", shortcut: "⌘R") {
            model.syncNow()
        })
        // Offline, a draft Gmail hasn't got yet is in no mailbox — the Drafts
        // list is Gmail's DRAFT label. This is the way back into it.
        if model.unsyncedDraftCount > 0 {
            actions.append(PaletteAction(
                model.unsyncedDraftCount == 1
                    ? "Reopen Draft Saved on This Device"
                    : "Reopen Drafts Saved on This Device (\(model.unsyncedDraftCount))",
                systemImage: "externaldrive.badge.exclamationmark") {
                model.resumeNewestLocalDraft()
            })
        }
        if model.outboxSummary.failed > 0 {
            actions.append(PaletteAction("Retry Failed Sends (\(model.outboxSummary.failed))",
                                         systemImage: "paperplane.circle") {
                model.retryFailedSends()
            })
        }
        if let t = model.selectedThread {
            actions.append(PaletteAction("Unsubscribe", systemImage: "envelope.arrow.triangle.branch") {
                model.beginUnsubscribe(t)
            })
            actions.append(PaletteAction("Block Sender", systemImage: "person.slash") {
                model.block(t, wholeDomain: false)
            })
            actions.append(PaletteAction("Block Domain", systemImage: "globe.badge.chevron.backward") {
                model.block(t, wholeDomain: true)
            })
        }
        #if os(iOS)
        // iOS has no API to make an app the default — only the user can, in
        // Settings. (UIApplicationCategory covers web browsers alone, so the
        // app can't even read back whether it won.) This is the deep link.
        actions.append(PaletteAction("Default Mail App Settings…", systemImage: "envelope.badge.shield.half.filled") {
            let target: URL? = {
                if #available(iOS 18.3, *) {
                    return URL(string: UIApplication.openDefaultApplicationsSettingsURLString)
                }
                return URL(string: UIApplication.openSettingsURLString)
            }()
            if let target { UIApplication.shared.open(target) }
        })
        #endif
        actions.append(PaletteAction("Google Client ID…", systemImage: "key") {
            model.showClientSetup = true
        })
        actions.append(PaletteAction("Manage Blocked Senders", systemImage: "hand.raised") {
            model.showBlocked = true
        })
        actions.append(PaletteAction("Go to All Mailboxes", systemImage: "rectangle.split.3x1",
                                     shortcut: "esc") {
            model.navigate(to: nil)
        })
        let boxes: [(String, MailboxFilter, String)] = [
            ("Go to Unified Inbox", .unified, "tray.full"),
            ("Go to Important", .important, "flag"),
            ("Go to Starred", .starred, "star"),
            ("Go to Newsletters", .newsletters, "newspaper"),
            ("Go to Updates", .updates, "bell"),
            ("Go to Other", .other, "tray"),
            ("Go to Open", .open, "clock"),
            ("Go to Drafts", .drafts, "doc.badge.ellipsis"),
            ("Go to Sent", .sent, "paperplane"),
            ("Go to Archived", .archived, "archivebox"),
            ("Go to Blocked", .blocked, "hand.raised"),
            ("Go to Spam", .spam, "xmark.bin"),
        ]
        for (title, box, icon) in boxes {
            actions.append(PaletteAction(title, systemImage: icon) { model.navigate(to: box) })
        }
        for account in model.accountStore.accounts {
            actions.append(PaletteAction("Go to \(account.email)", systemImage: "person.circle") {
                model.navigate(to: .account(account.id))
            })
        }
        return actions
    }

    /// Collapsed, it's icons only — every name in here is revealed by
    /// `railTitle`, which pops the moment the pointer lands rather than after
    /// the system's tooltip delay. Expanded, those same names sit on their
    /// rows and the footer gets room to spell out the sync status. Section
    /// headers stay dropped either way: their text is the only thing that
    /// would hold the rail wide when it's meant to be narrow. The mailboxes
    /// are one flat, draggable group, since fixed Inbox/Mail sections would
    /// only be a wall for a reorder to bump into.
    private var sidebar: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            List(selection: Binding(get: { model.mailbox },
                                    set: { model.navigate(to: $0) })) {
                railRows
            }
            #else
            // No selection binding on the phone. A collapsed split view
            // writes nil into it whenever it decides the sidebar's row is no
            // longer selected, and nil here means "no mailbox" — which sent
            // whatever you'd just picked back to the first page. The rows are
            // buttons instead (see `railButton`).
            List {
                railRows
            }
            #endif
            Hairline()
            footer
        }
        .scrollContentBackground(.hidden)
        .background(CWT.paperWarm)
        .font(CWT.body)
        .environment(\.railExpanded, sidebarExpanded)
        .navigationTitle("Spoon Email")
        #if os(macOS)
        .navigationSplitViewColumnWidth(sidebarExpanded ? RailWidth.expanded : RailWidth.collapsed)
        #endif
    }

    /// Go to a mailbox from the rail. On the phone that also means leaving
    /// the rail for the mail, which the list's selection used to do for us.
    private func pick(_ box: MailboxFilter?) {
        model.navigate(to: box)
        #if !os(macOS)
        if compactColumn == .detail {
            // Already "on" the detail as far as the binding knows; step off
            // it first so the change below is one the split view acts on.
            compactColumn = .sidebar
            Task { @MainActor in compactColumn = .detail }
        } else {
            compactColumn = .detail
        }
        #endif
    }

    @ViewBuilder private var railRows: some View {
                Section {
                    // The way home, for anyone who doesn't reach for Escape.
                    // Untagged, so the list can't select it — the board's
                    // "selection" is the absence of a mailbox.
                    Button {
                        pick(nil)
                    } label: {
                        RailIcon("All Mailboxes", systemImage: "rectangle.split.3x1")
                    }
                    .buttonStyle(.plain)
                    .moveDisabled(true)
                    .listRowBackground(model.mailbox == nil ? CWT.selection : Color.clear)
                }
                Section {
                    ForEach(order.items) { item in
                        RailIcon(item.title,
                                 systemImage: item.systemImage,
                                 badge: item == .open ? model.openUnreadCount : 0)
                            #if os(macOS)
                            .tag(item.filter)
                            #else
                            .railButton(item.filter, current: model.mailbox, pick: pick)
                            #endif
                            .contextMenu {
                                Toggle("Show in Main View", isOn: Binding(
                                    get: { order.isOnBoard(item) },
                                    set: { order.setOnBoard(item, $0) }
                                ))
                                if item == .blocked {
                                    Divider()
                                    // The list shows what the rules caught;
                                    // this is where the rules themselves live.
                                    Button("Manage Blocked…") { model.showBlocked = true }
                                }
                            }
                    }
                    .onMove { from, to in order.moveItems(from: from, to: to) }
                }
                AccountsSection(store: model.accountStore,
                                order: order,
                                current: model.mailbox,
                                pick: pick,
                                accountColor: model.accountColor,
                                addAccount: model.addAccount,
                                showClientSetup: { model.showClientSetup = true },
                                defaultComposeId: model.defaultComposeAccount?.id,
                                setDefaultCompose: model.setDefaultComposeAccount,
                                setColor: model.setAccountColor,
                                reconnect: model.reconnect,
                                progress: model.syncProgress)
    }


    /// Logo, sync state, and the width toggle. Narrow, the status has nowhere
    /// to go, so the logo carries it on hover; wide, it's just written out.
    @ViewBuilder private var footer: some View {
        let logo = Image("Logo").resizable().frame(width: 18, height: 18)
        if sidebarExpanded {
            HStack(spacing: 8) {
                logo
                if let offline = model.offlineStatus {
                    // Outranks the sync status: the user needs to know their
                    // mail isn't moving, and why, before anything else.
                    Text(offline)
                        .font(CWT.caption)
                        .foregroundStyle(model.isOnline ? CWT.ink2 : CWT.ink3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(model.isOnline
                              ? "Waiting on Gmail — queued mail goes out by itself"
                              : "No connection — drafts are saved on this device and queued mail sends when you're back")
                } else {
                    StatusLine(status: model.status) { line in
                        Text(line)
                            .font(CWT.caption)
                            .foregroundStyle(CWT.ink3)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 4)
                expandToggle
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        } else {
            VStack(spacing: 8) {
                expandToggle
                StatusLine(status: model.status) { line in
                    logo.railTitle(model.offlineStatus ?? line)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }

    private var expandToggle: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) { sidebarExpanded.toggle() }
        } label: {
            Image(systemName: sidebarExpanded ? "chevron.left.2" : "chevron.right.2")
                .imageScale(.medium)
                .foregroundStyle(CWT.ink2)
                .frame(minWidth: 22, minHeight: 22)
        }
        .buttonStyle(.plain)
        .help(sidebarExpanded ? "Collapse Sidebar (⌥⌘S)" : "Expand Sidebar (⌥⌘S)")
        .keyboardShortcut("s", modifiers: [.option, .command])
    }
}

/// The one view that watches the sync status (falling back to the version
/// number when idle), so a status change redraws this and nothing else.
private struct StatusLine<Content: View>: View {
    @ObservedObject var status: SyncStatus
    @ViewBuilder let content: (String) -> Content

    var body: some View {
        content(status.text
                ?? "v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
    }
}

struct UndoToast: View {
    let until: Date
    /// There's no link to send over, so the countdown is counting down to
    /// joining a queue, not to delivery. Saying "Sending in 5s" there is the
    /// line that made a queued message look like a lost one.
    let queued: Bool
    let undo: () -> Void
    let expired: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, Int(until.timeIntervalSince(context.date).rounded(.up)))
            HStack(spacing: 16) {
                Text(queued ? "Queued — it'll send when you're back online"
                            : "Sending in \(remaining)s")
                    .font(CWT.font(12))
                    .monospacedDigit()
                // ⌘Z lives on the Edit ▸ Undo menu item now, which routes to
                // the pending send while this toast is up.
                // Paper on ink: the style's default ink text vanished on the
                // ink bar, so the button was there but invisible.
                Button("Cancel send", action: undo)
                    .buttonStyle(.textAction(CWT.paper))
                    .help("Cancel Send (⌘Z)")
            }
            .foregroundStyle(CWT.paper)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(CWT.ink)
            .onChange(of: context.date) {
                if context.date >= until { expired() }
            }
        }
    }
}

struct AccountsSection: View {
    @ObservedObject var store: AccountStore
    @ObservedObject var order: SidebarOrder
    /// The mailbox on screen, and how to go to another — the phone's rows
    /// are buttons rather than list selections.
    let current: MailboxFilter?
    let pick: (MailboxFilter?) -> Void
    let accountColor: (String) -> Color
    let addAccount: () -> Void
    let showClientSetup: () -> Void
    /// The address new mail leaves from — resolved, so it's marked even when
    /// nothing was pinned and the first account is standing in.
    let defaultComposeId: String?
    let setDefaultCompose: (String) -> Void
    let setColor: (Account, String?) -> Void
    let reconnect: (Account) -> Void
    /// Which accounts are still pulling history — the rail's only durable
    /// answer to "is this one fully synced yet".
    @ObservedObject var progress: SyncProgress
    @Environment(\.railExpanded) private var expanded

    var body: some View {
        let accounts = order.sorted(store.accounts)
        Section {
            ForEach(accounts) { account in
                // Same color the account's rows wear in the thread list — with
                // the address gone, color and the filled/hollow ring are what
                // tell two accounts apart until you hover one.
                let broken = store.needsReauth.contains(account.id)
                let syncing = progress.threadsSoFar(account.id)
                RailIcon(account.email,
                         systemImage: account.includeInUnified ? "person.circle.fill" : "person.circle",
                         tint: accountColor(account.id),
                         // A dead token outranks everything: the account
                         // can't send or sync until it's reconnected. A
                         // backfill in progress outranks the compose pencil —
                         // the pencil is cosmetic, and whether this account's
                         // older mail has landed yet changes what you can
                         // trust the lists and search to show.
                         trailingSymbol: broken ? "exclamationmark.triangle.fill"
                                       : syncing != nil ? "clock.arrow.circlepath"
                                       : account.id == defaultComposeId ? "square.and.pencil" : nil,
                         trailingTint: broken ? .orange : syncing != nil ? CWT.orange : nil,
                         trailingText: progress.threadsLeft(account.id).map { "~\($0.formatted())" })
                #if os(macOS)
                .tag(MailboxFilter.account(account.id))
                #else
                .railButton(.account(account.id), current: current, pick: pick)
                #endif
                .contextMenu {
                    if broken {
                        Button {
                            reconnect(account)
                        } label: {
                            Label("Reconnect Account…", systemImage: "exclamationmark.triangle.fill")
                        }
                        Divider()
                    }
                    // Not a command — the one place the count behind the
                    // rail's marker is written out, on both platforms.
                    if let syncing {
                        if let left = progress.threadsLeft(account.id) {
                            Text("Syncing older mail — \(syncing.formatted()) threads so far, about \(left.formatted()) left")
                        } else {
                            Text("Syncing older mail — \(syncing.formatted()) threads so far")
                        }
                    } else {
                        Text("Fully synced")
                    }
                    Divider()
                    Toggle("Include in Unified Inbox", isOn: Binding(
                        get: { account.includeInUnified },
                        set: { _ in Task { await store.toggleUnified(account) } }
                    ))
                    // Replies always leave from the account that received the
                    // mail; this only steers brand-new messages.
                    Toggle("Send New Mail From This Account", isOn: Binding(
                        get: { account.id == defaultComposeId },
                        set: { _ in setDefaultCompose(account.id) }
                    ))
                    Divider()
                    Menu("Color") {
                        ForEach(AccountPalette.swatches) { swatch in
                            Button {
                                setColor(account, swatch.hex)
                            } label: {
                                // A filled dot rather than a plain checkmark:
                                // the point of the menu is which color, and a
                                // menu of twelve identical rows of text isn't
                                // that. The current one keeps the check too.
                                Label {
                                    Text(swatch.name)
                                } icon: {
                                    Image(systemName: account.colorHex?.caseInsensitiveCompare(swatch.hex) == .orderedSame
                                          ? "checkmark.circle.fill" : "circle.fill")
                                        .foregroundStyle(swatch.color)
                                }
                            }
                        }
                        Divider()
                        Button {
                            setColor(account, nil)
                        } label: {
                            Label("Automatic",
                                  systemImage: account.colorHex == nil ? "checkmark" : "wand.and.stars")
                        }
                    }
                    Divider()
                    if !broken {
                        Button("Reconnect Account…") { reconnect(account) }
                    }
                    Button("Remove Account", role: .destructive) {
                        Task { await store.removeAccount(account) }
                    }
                }
            }
            .onMove { from, to in order.moveAccounts(store.accounts, from: from, to: to) }
            Button(action: addAccount) {
                if expanded {
                    HStack(spacing: 8) {
                        Image(systemName: "plus.circle").imageScale(.large).frame(width: 22)
                        Text("Add Account…").font(CWT.font(12))
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 22)
                } else {
                    Image(systemName: "plus.circle")
                        .imageScale(.large)
                        .frame(maxWidth: .infinity, minHeight: 22)
                }
            }
            .buttonStyle(.plain)
            // Not draggable — it isn't a destination, it's the way to make one.
            .moveDisabled(true)
            .railTitle("Add Account…")
            .contextMenu {
                // The bundled client only admits our test users; this is the
                // door for everyone else.
                Button("Use Your Own Google Client ID…") { showClientSetup() }
            }
        }
    }
}

#if !os(macOS)
extension View {
    /// A rail row on the phone: tap to go to its mailbox, marked while it's
    /// the one on screen.
    func railButton(_ filter: MailboxFilter, current: MailboxFilter?,
                    pick: @escaping (MailboxFilter?) -> Void) -> some View {
        Button {
            pick(filter)
        } label: {
            self.frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(current == filter ? CWT.selection : Color.clear)
    }
}
#endif
