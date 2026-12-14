#if !os(macOS)
import SwiftUI
import MailCore

/// The phone's main view. The Mac's board puts every mailbox side by side;
/// a phone has room for exactly one, so the columns become pages and the
/// column headers become the bar across the top.
///
/// The page swipe lives on that top bar and nowhere else. A `TabView(.page)`
/// over the whole screen reads horizontal drags with the same gesture a
/// `List` uses for its swipe actions, and the pager always wins — which cost
/// us swipe-to-archive. Keeping the two gestures in separate parts of the
/// screen is what makes both work.
///
/// Which page you're on *is* `model.mailbox`, so tapping a mailbox in the rail
/// and swiping the bar are the same action and stay in step.
struct MailboxPager: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var order: SidebarOrder
    /// The reader has its own half of the screen (see RootView): rows select
    /// into it rather than pushing over the list.
    var split = false

    @State private var searchText = ""
    @StateObject private var searchList = ThreadListModel()
    /// The list a tapped row came from — the reader walks it to find what
    /// comes next. Whichever list is on screen claims it as it appears.
    @State private var readerList = ThreadListModel()
    /// Which way the last move went, so the incoming page slides in from the
    /// side you swiped from.
    @State private var forward = true

    private var items: [SidebarItem] { order.boardItems }

    /// What's on screen: one of the board's pages, or a mailbox the rail
    /// reached that isn't among them.
    private struct Page {
        let filter: MailboxFilter
        let title: String
        let systemImage: String
    }

    /// `model.mailbox` starts nil, so fall back to the first page. The rail
    /// can also point somewhere the pages don't go — an account, or a mailbox
    /// hidden from the main view (Spam and Blocked start out that way) — and
    /// that mailbox is shown on its own, a step to the left of the pages.
    private var current: Page {
        if let item = boardItem ?? (model.mailbox == nil ? items.first ?? .unified : nil) {
            return Page(filter: item.filter, title: item.title, systemImage: item.systemImage)
        }
        let box = model.mailbox ?? .unified
        if let item = SidebarItem.allCases.first(where: { $0.filter == box }) {
            return Page(filter: box, title: item.title, systemImage: item.systemImage)
        }
        var title = box.title
        if case .account(let id) = box {
            title = model.accountStore.accounts.first { $0.id == id }?.email ?? "Account"
        }
        return Page(filter: box, title: title, systemImage: "person.circle")
    }

    /// The board page `model.mailbox` names, if it names one.
    private var boardItem: SidebarItem? { items.first { $0.filter == model.mailbox } }
    /// Where the current page sits among the board's; nil off the board.
    private var index: Int? {
        if let boardItem { return items.firstIndex(of: boardItem) }
        return model.mailbox == nil && !items.isEmpty ? 0 : nil
    }
    private var previousItem: SidebarItem? {
        guard let index, index > 0 else { return nil }
        return items[index - 1]
    }
    private var nextItem: SidebarItem? {
        guard let index else { return items.first }
        return index + 1 < items.count ? items[index + 1] : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            if searchText.isEmpty {
                pagerBar
                Hairline()
                page
            } else {
                ThreadPageList(list: searchList, emptyText: "No matches", split: split) {
                    readerList = $0
                    // The reader's neighbor prefetch reads `activeList`; without
                    // this it's Mac-only and every advance renders from scratch.
                    model.activeList = $0
                }
            }
        }
        // The sidebar carries the status line and the version on the Mac, and
        // the phone has no sidebar — so every flash() the app made ("Send
        // cancelled", "Taken out of the queue") went nowhere, which is how a
        // working action came to look like a dead one. Put it on the phone.
        .safeAreaInset(edge: .bottom, spacing: 0) { PhoneStatusBar() }
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search all mail")
        .onChange(of: searchText) {
            guard !searchText.isEmpty else { return }
            searchList.observeSearch(db: model.db, query: searchText)
        }
        .toolbar {
            // Cmd-K is the Mac's way in and was the only way in — on a phone
            // with no hardware keyboard there was none at all, which left the
            // palette's recovery actions (reopening a draft saved on this
            // device, retrying a failed send) unreachable exactly when they
            // are what's needed.
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    model.showPalette = true
                } label: {
                    Image(systemName: "command")
                }
                .accessibilityLabel("Commands")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    model.compose()
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel("Compose")
            }
        }
        // One selection drives both layouts, so the open email survives the
        // Duo unfolding or a rotation: pushed here, or beside the list.
        .navigationDestination(isPresented: Binding(
            get: { !split && model.selectedThread != nil },
            set: { if !$0 { model.selectedThread = nil } }
        )) {
            ThreadReader(list: readerList)
        }
        .overlay {
            if items.isEmpty, model.mailbox == nil {
                EmptyState(title: "No mailboxes", systemImage: "rectangle.split.3x1",
                           detail: "Long-press a mailbox in the sidebar to show it here.")
            }
        }
    }

    // MARK: - Top bar

    /// Swipe it, or tap the mailbox either side of the current one.
    private var pagerBar: some View {
        VStack(spacing: 5) {
            HStack(spacing: 8) {
                sideLabel(previousItem, alignment: .leading, chevron: "chevron.left")
                currentLabel
                sideLabel(nextItem, alignment: .trailing, chevron: "chevron.right")
            }
            .padding(.horizontal, 12)
            dots
        }
        .padding(.top, 6)
        .padding(.bottom, 7)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 15)
                .onEnded { value in
                    // Ignore anything closer to vertical than horizontal —
                    // that's a scroll heading for the list below.
                    guard abs(value.translation.width) > abs(value.translation.height),
                          abs(value.translation.width) > 40 else { return }
                    move(by: value.translation.width < 0 ? 1 : -1)
                }
        )
    }

    private var currentLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: current.systemImage)
                .imageScale(.small)
                .foregroundStyle(CWT.ink2)
            Text(current.title)
                .font(CWT.font(15, bold: true))
                .lineLimit(1)
            if current.filter == .open, model.openUnreadCount > 0 {
                Tag(text: "\(model.openUnreadCount)")
            }
        }
        .frame(maxWidth: .infinity)
        .layoutPriority(1)
    }

    private func sideLabel(_ item: SidebarItem?, alignment: Alignment, chevron: String) -> some View {
        Group {
            if let item {
                Button {
                    move(to: item)
                } label: {
                    HStack(spacing: 2) {
                        if alignment == .leading {
                            Image(systemName: chevron).imageScale(.small)
                        }
                        Text(item.title)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if alignment == .trailing {
                            Image(systemName: chevron).imageScale(.small)
                        }
                    }
                }
                .buttonStyle(.textAction(CWT.ink2))
            }
        }
        .frame(maxWidth: .infinity, alignment: alignment)
    }

    /// Where you are in the run of mailboxes — the one thing a single-page
    /// view loses that the board gave you for free.
    private var dots: some View {
        HStack(spacing: 5) {
            ForEach(items) { item in
                Rectangle()
                    .fill(item.filter == current.filter ? CWT.ink : CWT.hairline)
                    .frame(width: 5, height: 5)
            }
        }
    }

    // MARK: - Page

    private var page: some View {
        ZStack {
            MailboxPage(filter: current.filter, split: split) {
                readerList = $0
                model.activeList = $0
            }
                .id(current.filter)
                .transition(.asymmetric(
                    insertion: .move(edge: forward ? .trailing : .leading),
                    removal: .move(edge: forward ? .leading : .trailing)
                ))
        }
        .clipped()
    }

    // MARK: - Moving

    private func move(by offset: Int) {
        // Off the board there's only one way to go: on to its first page.
        let target = index.map { $0 + offset } ?? (offset > 0 ? 0 : -1)
        guard items.indices.contains(target) else { return }
        move(to: items[target])
    }

    private func move(to item: SidebarItem) {
        guard item.filter != current.filter else { return }
        forward = (items.firstIndex(of: item) ?? 0) > (index ?? -1)
        withAnimation(.easeInOut(duration: 0.22)) {
            model.mailbox = item.filter
            // The reader walks the list it was opened from; that list is leaving.
            model.selectedThread = nil
        }
    }
}

/// One mailbox as a page, with its own live query.
private struct MailboxPage: View {
    let filter: MailboxFilter
    let split: Bool
    let onActive: (ThreadListModel) -> Void
    @EnvironmentObject var model: AppModel
    @StateObject private var list = ThreadListModel(pageSize: 50)

    var body: some View {
        ThreadPageList(list: list, emptyText: "Nothing here", split: split, onActive: onActive)
            .onAppear { list.observe(db: model.db, filter: filter) }
    }
}

/// The reader's half of the split layout.
struct SplitReader: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if model.selectedThread != nil, let list = model.activeList {
            ThreadReader(list: list)
        } else {
            EmptyState(title: "No email selected", systemImage: "envelope")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(CWT.paper)
        }
    }
}

/// One conversation, read in place: pull past the bottom (or archive) and the
/// next one from the list it was opened from loads into the same screen, so
/// a whole inbox can be read without bouncing back to the list.
private struct ThreadReader: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var list: ThreadListModel
    /// `model.selectedThread` is what's on screen, but it clears the moment a
    /// pop starts — and the outgoing screen still needs something to draw.
    @State private var last: MailThread?
    /// Where `current` last sat in the list. Once it's archived it leaves the
    /// list, and whatever slid into its slot is the next one to read.
    @State private var position = 0

    private var current: MailThread? { model.selectedThread ?? last }

    private var next: MailThread? {
        guard let current else { return nil }
        let threads = list.threads
        if let idx = threads.firstIndex(where: { $0.key == current.key }) {
            return idx + 1 < threads.count ? threads[idx + 1] : nil
        }
        return position < threads.count ? threads[position] : nil
    }

    private var previous: MailThread? {
        guard let current else { return nil }
        let threads = list.threads
        let idx = threads.firstIndex(where: { $0.key == current.key }) ?? position
        return idx > 0 && idx - 1 < threads.count ? threads[idx - 1] : nil
    }

    var body: some View {
        if let current {
            ThreadDetailView(thread: current,
                             onArchive: {
                                 // Slide to the next thread like the pull does —
                                 // the motion also covers the page's load time.
                                 model.readerSlideForward = true
                                 withAnimation(CWT.nav) { advance(orClose: true) }
                                 model.archive(current)
                             },
                             nextThread: next,
                             previousThread: previous,
                             onPullNext: { advance(orClose: false) },
                             onPullPrevious: { retreat() })
                .onAppear { last = current; track() }
                .onChange(of: model.selectedThread) { _, new in
                    if let new { last = new }
                }
                .onChange(of: list.threads) { track() }
        }
    }

    private func track() {
        if let idx = list.threads.firstIndex(where: { $0.key == current?.key }) {
            position = idx
        }
        // Keep a page of threads ahead of the reader.
        if list.threads.count - position < 10 { list.loadMore(db: model.db) }
    }

    private func retreat() {
        guard let previous else { return }
        position = list.threads.firstIndex { $0.key == previous.key } ?? position
        model.selectedThread = previous
    }

    private func advance(orClose: Bool) {
        if let next {
            position = list.threads.firstIndex { $0.key == next.key } ?? position
            model.selectedThread = next
        } else if orClose {
            model.selectedThread = nil
        }
    }
}

/// The rows themselves, shared by the mailbox pages and the search results.
private struct ThreadPageList: View {
    @ObservedObject var list: ThreadListModel
    @EnvironmentObject var model: AppModel
    let emptyText: String
    let split: Bool
    let onActive: (ThreadListModel) -> Void

    var body: some View {
        List {
            ForEach(list.threads, id: \.key) { thread in
                Button {
                    // A queued send or a draft only this device has opens in
                    // the composer, not the reader — see openPendingRow.
                    if model.openPendingRow(thread) { return }
                    // Beside the list the reader slides between threads, as
                    // on the Mac; a push brings its own animation.
                    if split { model.select(thread) } else { model.selectedThread = thread }
                } label: {
                    HStack(spacing: 8) {
                        ThreadRow(thread: thread, accountColor: model.accountColor(thread.accountId))
                        if !split {
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                    .collapsed(list.collapsing.contains(thread.key))
                }
                .buttonStyle(.plain)
                .listRowSeparatorTint(CWT.hairline)
                // A queued or failed send is not a thread you can file, so the
                // commit swipe stops it instead of archiving it.
                .modifier(SwipeToCommit(
                    label: thread.pendingKind == .queued || thread.pendingKind == .failed
                        ? "Cancel send"
                        : (model.mailbox == .spam ? "Not Spam" : "Archive"),
                    systemImage: thread.pendingKind == .queued || thread.pendingKind == .failed
                        ? "xmark.circle"
                        : (model.mailbox == .spam ? "checkmark.shield" : "archivebox"),
                    background: split && model.selectedThread?.key == thread.key ? CWT.selection : nil
                ) {
                    if thread.pendingKind == .queued || thread.pendingKind == .failed {
                        if let sourceId = thread.pendingSourceId { model.cancelQueuedSend(id: sourceId) }
                    } else if model.mailbox == .spam {
                        model.notSpam(thread)
                    } else {
                        model.archive(thread)
                    }
                })
                .swipeActions(edge: .leading) {
                    Button {
                        model.markRead(thread, read: thread.isUnread)
                    } label: {
                        Label(thread.isUnread ? "Read" : "Unread", systemImage: "envelope.badge")
                    }
                    .tint(CWT.ink)
                    Button {
                        model.toggleOpen(thread)
                    } label: {
                        Label("Open", systemImage: "clock")
                    }
                    .tint(CWT.orange)
                }
                .contextMenu { ThreadContextMenu(thread: thread) }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(CWT.paper)
        .refreshable { await model.syncAndWait() }
        .onAppear { onActive(list) }
        .onScrollGeometryChange(for: Bool.self) { geo in
            geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 600
        } action: { _, nearBottom in
            if nearBottom { list.loadMore(db: model.db) }
        }
        .overlay {
            if list.threads.isEmpty {
                Text(emptyText)
                    .font(CWT.caption)
                    .foregroundStyle(CWT.ink3)
            }
        }
    }
}

/// A left swipe on a row that acts when you let go. `swipeActions` only does
/// that for a swipe across most of the row; anything shorter parks a button
/// you then have to press. Here the row follows the finger over a green
/// strip, and releasing past `threshold` (about where that button would have
/// parked) commits.
private struct SwipeToCommit: ViewModifier {
    let label: String
    let systemImage: String
    /// The row's resting background. It's set here because the strip has to
    /// be drawn in the row background to reach the cell's edges.
    let background: Color?
    let action: () -> Void
    @State private var offset: CGFloat = 0
    private static let threshold: CGFloat = 72

    func body(content: Content) -> some View {
        content
            .offset(x: offset)
            .gesture(LeftPan { pan in
                let x = min(0, pan.translation(in: pan.view).x)
                switch pan.state {
                case .changed:
                    offset = x
                case .ended where x < -Self.threshold:
                    // Off the edge; the row's collapse takes it from there.
                    withAnimation(.easeOut(duration: 0.15)) { offset = -(pan.view?.bounds.width ?? 0) }
                    action()
                case .ended, .cancelled:
                    withAnimation(.easeOut(duration: 0.15)) { offset = 0 }
                default:
                    break
                }
            })
            // nil at rest keeps the list's own row background.
            .listRowBackground(offset == 0 && background == nil ? nil : ZStack(alignment: .trailing) {
                background ?? .clear
                CWT.green
                    .frame(width: max(0, -offset))
                    .overlay(alignment: .trailing) {
                        Image(systemName: systemImage)
                            .foregroundStyle(.white)
                            .padding(.trailing, 24)
                    }
                    .clipped()
            })
            .sensoryFeedback(.impact, trigger: offset < -Self.threshold)
            .accessibilityAction(named: label, action)
    }
}

/// A pan that begins only for leftward, mostly-horizontal drags, so vertical
/// scrolling and the leading swipe actions carry on as before. (A SwiftUI
/// `DragGesture` on a list row takes the scroll away with it.)
private struct LeftPan: UIGestureRecognizerRepresentable {
    let handle: (UIPanGestureRecognizer) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) { handle(pan) }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer, let view = pan.view else { return false }
            let v = pan.velocity(in: view)
            guard v.x < 0, abs(v.x) > abs(v.y) else { return false }
            // With the leading actions pulled open the cell sits shifted
            // right; the swipe back that closes them must not archive.
            var list = view.superview
            while let s = list, !(s is UIScrollView) { list = s.superview }
            return view.convert(CGPoint.zero, to: list).x < 40
        }
    }
}



/// Status line for the phone: whatever the app last said, the offline state if
/// it is more pressing, and the build number when there is nothing to report —
/// so "which version am I on" is answerable without a Mac.
private struct PhoneStatusBar: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var status = AppModel.shared.status
    @ObservedObject private var progress = AppModel.shared.syncProgress

    private var version: String {
        let i = Bundle.main.infoDictionary
        return "v" + (i?["CFBundleShortVersionString"] as? String ?? "?")
    }

    var body: some View {
        let line = model.offlineStatus ?? status.text ?? version
        let speaking = model.offlineStatus != nil || status.text != nil
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(line)
                .foregroundStyle(speaking ? CWT.ink : CWT.ink3)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            // Always on while any account is still fetching history: the
            // line beside it goes quiet between chunks, which read as done.
            if let left = progress.threadsLeft {
                Text("~\(left.formatted()) to sync")
                    .foregroundStyle(CWT.ink3)
                    .lineLimit(1)
                    .monospacedDigit()
            }
        }
            .font(CWT.caption)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.bar)
            .animation(.easeInOut(duration: 0.15), value: line)
    }
}
#endif
