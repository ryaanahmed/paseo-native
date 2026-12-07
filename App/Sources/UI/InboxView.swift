// The inbox (Mac only): one pane for the index, reader and new message form, with a shared reading column.
// The discussion sheet starts a session on a picked model.

#if os(macOS)
import PaseoKit
import SwiftUI

struct InboxView: View {
    @Environment(AppModel.self) private var model
    /// Made once, so the environment's link action keeps its identity between passes.
    @State private var links: InboxLinks

    init(model: AppModel) {
        _links = State(initialValue: InboxLinks(model: model))
    }

    var body: some View {
        @Bindable var inbox = model.inbox
        page
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.surface0)
            .environment(\.openURL, links.action)
            .sheet(item: $inbox.discussing) { source in DiscussSheet(source: source) }
            .task { await model.followInboxGroups() }
    }

    /// The index, or what it opened in its place.
    @ViewBuilder private var page: some View {
        switch model.inbox.selection {
        case nil:
            InboxIndexView()
        case .write:
            VStack(spacing: 0) {
                InboxBackBar()
                PaneDivider(.horizontal)
                InboxWriteView()
            }
        case .conversation(let id):
            if let open = model.inbox.open, open.id == id {
                InboxConversationView(conversation: open).id(id)
            } else {
                VStack(spacing: 0) {
                    InboxBackBar()
                    PaneDivider(.horizontal)
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
}

/// A link in a message: a file path opens as a file tab on the inbox's host; anything else goes to the system.
@MainActor private final class InboxLinks {
    let action: OpenURLAction

    init(model: AppModel) {
        action = OpenURLAction { [weak model] url in
            model?.openInboxLink(url) == true ? .handled : .systemAction
        }
    }
}

/// The way back to the index from the reader or the new message form, as u does.
private struct InboxBackBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack {
            Button { model.performNav(.backToIndex) } label: {
                Label(model.inbox.showDone ? "Archive" : "Inbox", systemImage: "chevron.left").font(.ui(size: 13))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accentBright)
            .help("Back to the list (u)")
            Spacer()
        }
        .frame(height: 34)
        .modifier(InboxColumn())
    }
}

// MARK: Index

/// The inbox shows what waits on the owner, then the dimmed seats and co-founder sections. The archive shows
/// closed conversations.
private struct InboxIndexView: View {
    @Environment(AppModel.self) private var model
    @FocusState private var filterFocused: Bool

    var body: some View {
        @Bindable var inbox = model.inbox
        let groups = model.inboxGroups
        let index = groups.index
        let done = model.inbox.showDone
        let drafts = model.inbox.drafts.conversationsWithDrafts
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                listButton(showsDone: false, selected: !done)
                listButton(showsDone: true, selected: done)
                TextField("Filter (/)", text: $inbox.filter)
                    .textFieldStyle(.roundedBorder).font(.ui(size: 13))
                    .frame(maxWidth: 260)
                    .focused($filterFocused)
                    // Return keeps the filter and gives the keys to the rows; Esc clears it.
                    .onSubmit { leaveFilter(clearing: false) }
                    .onExitCommand { leaveFilter(clearing: true) }
                Spacer()
                Button { model.inbox.newMessage() } label: {
                    Label("Write", systemImage: "square.and.pencil").font(.ui(size: 13))
                }
                .buttonStyle(.plain)
                .help("Write to a seat")
            }
            .frame(height: 44)
            .modifier(InboxColumn())
            PaneDivider(.horizontal)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(index.waiting) { row in
                            InboxIndexRowView(row: row, dimmed: false, status: nil,
                                              draft: row.conversationId.map { drafts.contains($0) } ?? false)
                        }
                        if !index.waiting.isEmpty && !index.onSeats.isEmpty {
                            Rectangle().fill(Theme.borderAccent.opacity(0.5)).frame(height: 1)
                                .padding(.vertical, 6)
                        }
                        ForEach(index.onSeats) { row in
                            InboxIndexRowView(row: row, dimmed: true, status: row.conversationId.flatMap { groups.seatStatuses[$0] },
                                              draft: row.conversationId.map { drafts.contains($0) } ?? false)
                        }
                        if !index.withCoFounder.isEmpty {
                            if !index.waiting.isEmpty || !index.onSeats.isEmpty {
                                Rectangle().fill(Theme.borderAccent.opacity(0.5)).frame(height: 1)
                                    .padding(.vertical, 6)
                            }
                            Text("With John").font(.ui(size: 12)).foregroundStyle(Theme.muted)
                                .padding(.vertical, 6)
                                .modifier(InboxColumn(probe: .coFounderSectionTitle))
                            ForEach(index.withCoFounder) { row in
                                InboxIndexRowView(row: row, dimmed: true, status: nil,
                                                  draft: row.conversationId.map { drafts.contains($0) } ?? false)
                            }
                        }
                        if index.isEmpty {
                            Text(emptyText(done: done)).font(.ui(size: 13)).foregroundStyle(Theme.muted)
                                .padding(.vertical, 18)
                                .modifier(InboxColumn())
                        }
                    }
                    .padding(.vertical, 6)
                }
                .background { NavListFollower(list: .inbox, proxy: proxy) }
            }
            if let error = model.inbox.lastError {
                Text(error).font(.ui(size: 11)).foregroundStyle(Theme.destructive).lineLimit(2)
                    .padding(.vertical, 10)
                    .modifier(InboxColumn())
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusInboxFilter)) { _ in filterFocused = true }
    }

    @ViewBuilder private func listButton(showsDone: Bool, selected: Bool) -> some View {
        let button = Button {
            if model.inbox.showDone != showsDone { model.performNav(.toggleDone) }
        } label: {
            Label(showsDone ? "Archive" : "Inbox", systemImage: showsDone ? "archivebox" : "tray")
                .font(.ui(size: 16, weight: selected ? .medium : .regular))
                .foregroundStyle(selected ? Color.primary : Theme.muted)
        }
        .help(showsDone ? "Closed conversations (d)" : "Open conversations (d)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        #if DEBUG
        if InboxListButtonProbe.recording {
            button.buttonStyle(InboxListButtonProbe(showsDone: showsDone, selected: selected))
        } else {
            button.buttonStyle(.plain)
        }
        #else
        button.buttonStyle(.plain)
        #endif
    }

    private func emptyText(done: Bool) -> String {
        if !model.inbox.filter.isEmpty { return String(localized: "Nothing matches the filter", bundle: AppBuild.resources) }
        return done ? String(localized: "No conversations in Archive", bundle: AppBuild.resources)
            : String(localized: "Nothing waiting", bundle: AppBuild.resources)
    }

    /// Leaves the filter for nav mode, with the highlight on the first row it kept.
    private func leaveFilter(clearing: Bool) {
        if clearing { model.inbox.filter = "" }
        filterFocused = false
        model.keyboard.inboxRow = nil
        model.performNav(.leaveText)
    }
}

#if DEBUG
/// Lets an offscreen test trigger the rendered buttons without routing mouse events through the window server.
struct InboxListButtonProbe: PrimitiveButtonStyle {
    @MainActor struct ButtonState {
        let selected: Bool
        let configuration: Configuration

        func press() { configuration.trigger() }
    }

    static var recording = false
    static var buttons: [Bool: ButtonState] = [:]

    let showsDone: Bool
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(.plain)
            .onChange(of: selected, initial: true) {
                Self.buttons[showsDone] = ButtonState(selected: selected, configuration: configuration)
            }
    }
}
#endif

/// One row of the index. A conversation shows its subject, seat and last words (or the seat's state while it waits on
/// the seat); a session waiting on him shows its question; a discussion has its close button.
private struct InboxIndexRowView: View {
    let row: InboxIndexRow
    let dimmed: Bool
    let status: InboxSeatStatus?
    let draft: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Button { model.openInboxRow(row) } label: {
                HStack(alignment: .top, spacing: 4) {
                    InboxMarks(waitingOnYou: row.waitingOnYou, card: row.card).padding(.top, 2)
                    content
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            if case .discussion(let d) = row.item {
                Button { model.closeDiscussion(d) } label: { Image(systemName: "xmark").font(.ui(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(Theme.muted).padding(.top, 3)
                    .help("Close the discussion: archives it and its running workers")
                    .accessibilityLabel("Close discussion")
            }
        }
        .padding(.leading, 8).padding(.trailing, 14).padding(.vertical, 7)
        .opacity(dimmed ? 0.55 : 1)
        .navRow(.inbox, id: row.id, cornerRadius: 6)
        .modifier(InboxColumn(probe: .indexRow(row.id)))
    }

    private var help: String {
        switch row.item {
        case .conversation: String(localized: "Open the conversation", bundle: AppBuild.resources)
        case .prompt(let p): p.tooltip ?? String(localized: "Open the session at its question", bundle: AppBuild.resources)
        case .discussion: String(localized: "Open the discussion", bundle: AppBuild.resources)
        }
    }

    @ViewBuilder private var content: some View {
        switch row.item {
        case .conversation(let c):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(c.subject).font(.ui(size: 13)).lineLimit(1)
                    Spacer(minLength: 8)
                    if draft { Text("draft").font(.ui(size: 11)).foregroundStyle(Theme.accent) }
                    if let at = c.updatedAt { InboxTime(date: at).font(.ui(size: 11)).foregroundStyle(Theme.muted) }
                }
                HStack(spacing: 6) {
                    Text(c.seat)
                    if let status {
                        Text(verbatim: "·")
                        Text(seatStatusText(status))
                    } else if !c.snippet.isEmpty {
                        Text(verbatim: "·")
                        Text(c.snippet)
                    }
                }
                .font(.ui(size: 11)).foregroundStyle(Theme.muted).lineLimit(1)
            }
        case .prompt(let p):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Image(systemName: "questionmark.bubble").font(.ui(size: 11)).foregroundStyle(Theme.dotWarning)
                    Text(p.sessionTitle).font(.ui(size: 13)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(p.hostLabel).font(.ui(size: 11)).foregroundStyle(Theme.muted).lineLimit(1)
                }
                Text(p.count > 1 ? String(localized: "\(p.request) and \(p.count - 1) more", bundle: AppBuild.resources) : p.request)
                    .font(.ui(size: 11)).foregroundStyle(Theme.muted).lineLimit(1)
            }
        case .discussion(let d):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Image(systemName: "bubble.left.and.bubble.right").font(.ui(size: 11))
                        .foregroundStyle(d.running ? Theme.dotRunning : Theme.muted)
                    Text(d.title.hasPrefix(SAInbox.discussTitlePrefix) ? String(d.title.dropFirst(SAInbox.discussTitlePrefix.count)) : d.title)
                        .font(.ui(size: 13)).lineLimit(1)
                    Spacer(minLength: 8)
                }
                if let m = d.model { Text(m).font(.ui(size: 11)).foregroundStyle(Theme.muted).lineLimit(1) }
            }
        }
    }
}

/// The index's mark column: a dot while the row waits on him, and a card's mark. Each mark keeps its slot, so the
/// rows' text lines up whichever marks they carry.
private struct InboxMarks: View {
    let waitingOnYou: Bool
    let card: Bool

    var body: some View {
        HStack(spacing: 2) {
            slot(waitingOnYou) {
                Image(systemName: "circle.fill").font(.ui(size: 7)).foregroundStyle(Theme.accent)
                    .help("Waiting on you").accessibilityLabel("Waiting on you")
            }
            .frame(width: 12)
            slot(card) {
                Image(systemName: "list.bullet.rectangle").font(.ui(size: 10)).foregroundStyle(Theme.muted)
                    .help("A decision card").accessibilityLabel("Card")
            }
            .frame(width: 14)
        }
        .frame(width: 30, height: 16, alignment: .leading)
    }

    @ViewBuilder private func slot(_ shown: Bool, @ViewBuilder _ mark: () -> some View) -> some View {
        if shown { mark() } else { Color.clear }
    }
}

private func seatStatusText(_ status: InboxSeatStatus) -> String {
    switch status {
    case .midTurn: String(localized: "mid-turn, delivers when it ends", bundle: AppBuild.resources)
    case .idle: String(localized: "idle", bundle: AppBuild.resources)
    }
}

/// Today's messages show the time; older ones the date.
private struct InboxTime: View {
    let date: Date

    var body: some View {
        if Calendar.current.isDateInToday(date) {
            Text(date, format: .dateTime.hour().minute())
        } else {
            Text(date, format: .dateTime.day().month(.abbreviated))
        }
    }
}

// MARK: Conversation

private struct InboxConversationView: View {
    let conversation: InboxConversation
    @Environment(AppModel.self) private var model
    @FocusState private var focus: InboxFocus?
    /// Opens at the newest message. While he is at the bottom, messages the poll brings keep it there; once he
    /// scrolls up, they leave his place alone. `InboxFollow` keeps `following`.
    @State private var position = ScrollPosition(idType: String.self, edge: .bottom)
    @State private var following = true
    /// Space, the arrows and the paging keys while this reader is on screen.
    @State private var keyScrolls = TimelineKeyScrolls()
    /// The index of the first message laid out in full: the newest ones when the conversation opened, and every
    /// message that arrives while it is open. Fixed at the opening, so no row moves between the two stacks.
    @State private var firstFull: Int
    private static let bottomID = "inbox-bottom"
    /// How many of the newest messages an opening lays out in full: enough to fill a tall window.
    private static let fullyLaidOut = 16

    init(conversation: InboxConversation) {
        self.conversation = conversation
        _firstFull = State(initialValue: max(0, conversation.messages.count - Self.fullyLaidOut))
    }

    /// The messages in the lazy stack: those older than the ones laid out in full.
    private var older: ArraySlice<InboxMessage> { conversation.messages.prefix(firstFull) }
    /// The messages laid out in full: the newest at the opening, and every one that arrived since.
    private var newer: ArraySlice<InboxMessage> { conversation.messages.dropFirst(firstFull) }

    var body: some View {
        let question = model.inbox.openQuestion
        // Read here so the view redraws when focus moves and its key handlers see where it is now.
        let focused = focus
        VStack(spacing: 0) {
            InboxBackBar()
            VStack(alignment: .leading, spacing: 3) {
                Text(conversation.subject).font(.ui(size: 17, weight: .medium)).lineLimit(2)
                HStack(spacing: 6) {
                    Text(conversation.seat)
                    if let status = model.inboxGroups.seatStatuses[conversation.id] { Text(verbatim: "·"); Text(seatStatusText(status)) }
                    if conversation.state == .closed { Text(verbatim: "·"); Text("closed") }
                }
                .font(.ui(size: 12)).foregroundStyle(Theme.muted)
                if conversation.isForCoFounderOnly {
                    Text("Asked of John. You can answer it too.")
                        .font(.ui(size: 12)).foregroundStyle(Theme.muted)
                        .modifier(InboxColumnProbe(target: .coFounderReaderNote))
                }
            }
            .padding(.bottom, 12)
            .modifier(InboxColumn())
            Rectangle().fill(Theme.borderAccent).frame(height: 1)

            // The older messages stay lazy; the newest are laid out in full below them, with the bottom marker.
            // A lazy stack places a row it has not measured from estimated heights, so with every row lazy the
            // scroll to the marker could come to rest where no row was mounted (a blank pane), or part way up.
            // Laid out in full, the marker's place is exact and the opening's one scroll lands on it.
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Color.clear.frame(height: 6)
                    if firstFull > 0 {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            InboxMessageRows(messages: older).equatable()
                        }
                    }
                    InboxMessageRows(messages: newer).equatable()
                    Color.clear.frame(height: 6).id(Self.bottomID)
                }
                .scrollTargetLayout()
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .modifier(InboxFollow(following: $following, position: $position, keyScrolls: keyScrolls))
            .onAppear {
                // Opening a conversation shows its newest message: one scroll, from the opening.
                scrollToNewest()
            }

            Rectangle().fill(Theme.borderAccent).frame(height: 1)
            composer(question: question)
        }
        // A send of his, by key or button, shows his message: one scroll per send. It also ends text mode as Esc
        // does, so the reader holds the keys and j, k, i, u and e work at once; r starts the next reply. The
        // draft is empty after a send, so nothing is lost. A failed send counts nothing and keeps the box focused.
        // An answer removes the option buttons, so a focused one goes without a focus change to report: the
        // control's hold on the keys is let go here, as Esc lets go of it.
        .onChange(of: model.inbox.sends) {
            scrollToNewest()
            focus = nil
            model.keyboard.controlHoldsKeys = false
            model.performNav(.leaveText)
        }
        .onAppear { model.keyboard.showReader(keyScrolls) }
        .onDisappear { model.keyboard.hideReader(keyScrolls) }
        .inboxKeyboard($focus, focused: focused, order: tabOrder(question: question), press: press, step: step)
        .inboxNavKeys($focus, focused: focused)
    }

    /// The reply box, kept as this conversation's draft in the store.
    private var text: Binding<String> {
        let drafts = model.inbox.drafts
        let id = conversation.id
        return Binding(get: { drafts.reply(id) }, set: { drafts.setReply($0, for: id) })
    }

    private var canSend: Bool {
        !model.inbox.drafts.reply(conversation.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !model.inbox.busy
    }

    private func tabOrder(question: InboxMessage?) -> [InboxFocus] {
        InboxTabOrder.conversation(options: question?.options.map(\.n) ?? [], canAnswer: !model.inbox.busy, canSend: canSend,
                                   canClose: conversation.state != .closed && !model.inbox.busy)
    }

    /// Space on a focused control: presses a button or the checkbox, or moves the delivery menu to its next choice.
    private func press(_ target: InboxFocus) -> Bool {
        switch target {
        case .option(let n): answer(n)
        case .send: if canSend { reply() } else { return false }
        case .delivery: model.inbox.delivery = cycledChoice(InboxDelivery.allCases, from: model.inbox.delivery, by: 1)
        case .closeAfterSending: model.inbox.closeAfterSending.toggle()
        case .discuss: discuss()
        case .done: close()
        case .to, .subject, .text: return false
        }
        return true
    }

    /// The arrow keys on the focused delivery menu move its choice.
    private func step(_ target: InboxFocus, by offset: Int) -> Bool {
        guard target == .delivery else { return false }
        model.inbox.delivery = cycledChoice(InboxDelivery.allCases, from: model.inbox.delivery, by: offset)
        return true
    }

    private func composer(question: InboxMessage?) -> some View {
        @Bindable var inbox = model.inbox
        return VStack(alignment: .leading, spacing: 8) {
            if let question {
                HStack(spacing: 6) {
                    Text("Answer").font(.ui(size: 12)).foregroundStyle(Theme.muted)
                    ForEach(question.options, id: \.n) { o in
                        Button("\(o.n)") { answer(o.n) }
                            .font(.ui(size: 13, weight: .medium))
                            .help(o.text)
                            .disabled(model.inbox.busy)
                            .focusable()
                            .focused($focus, equals: .option(o.n))
                    }
                    Text("or press its number; the text below goes with it as a note")
                        .font(.ui(size: 11)).foregroundStyle(Theme.extraMuted).lineLimit(1)
                }
            }
            InboxTextBox(text: text, placeholder: question == nil
                ? String(localized: "Reply to \(conversation.seat)…", bundle: AppBuild.resources)
                : String(localized: "Reply to \(conversation.seat), or a note for your answer…", bundle: AppBuild.resources),
                focus: $focus, send: reply)
                .modifier(InboxColumnProbe(target: .replyBox))
            HStack(spacing: 10) {
                InboxSendControl(delivery: $inbox.delivery, closeAfterSending: $inbox.closeAfterSending,
                                 enabled: canSend, busy: model.inbox.busy, focus: $focus) { reply() }
                Button("Discuss…") { discuss() }
                    .help("Start a separate session about this; the seat is not interrupted")
                    .focusable()
                    .focused($focus, equals: .discuss)
                Spacer()
                if conversation.state != .closed {
                    Button("Archive") { close() }
                        .help("Archive the conversation and return to the list (e)")
                        .disabled(model.inbox.busy)
                        .focusable()
                        .focused($focus, equals: .done)
                }
            }
        }
        .padding(.vertical, 12)
        .modifier(InboxColumn())
    }

    private var client: InboxClient? { model.inboxClient() }

    /// The conversation's one programmatic scroll, to the bottom marker. It is issued from an event (the opening,
    /// a send), never from a layout or geometry callback.
    private func scrollToNewest() {
        #if DEBUG
        InboxRowProbe.scrolls += 1
        #endif
        following = true
        position.scrollTo(id: Self.bottomID, anchor: .bottom)
    }

    /// Opens the discussion sheet with the reply box's unsent text, which the discussion's first message carries.
    private func discuss() {
        model.inbox.discussing = .conversation(id: conversation.id, subject: conversation.subject,
                                               unsentReply: model.inbox.drafts.reply(conversation.id))
    }

    private func reply() {
        guard canSend, !inputMethodComposing(), let client else { return }
        Task { _ = await model.inbox.reply(client: client) }
    }

    private func answer(_ n: Int) {
        model.answerInboxCard(n)
    }

    /// The Archive button and e both close the conversation and return to the list.
    private func close() {
        model.archiveInboxConversation()
    }
}

/// A run of the open conversation's messages, compared by value. A keystroke in the reply box and each scroll step
/// run the conversation's `body` again, and a message arriving changes only the newer run, so the older messages'
/// run is left alone and their lazy stack keeps the height it estimated. Updated, the stack estimated its rows
/// again: everything below it moved, at an unchanged offset, by 119 points when a message arrived and by hundreds
/// to thousands on a wheel step, so he lost his place.
private struct InboxMessageRows: View, Equatable {
    let messages: ArraySlice<InboxMessage>

    nonisolated static func == (a: Self, b: Self) -> Bool { a.messages == b.messages }

    var body: some View {
        ForEach(messages) { m in
            InboxMessageRow(message: m)
        }
    }
}

/// One message row, with what the store derived for it: its parsed text, whether it is the open card question, and
/// the option his answer chose.
private struct InboxMessageRow: View {
    let message: InboxMessage
    @Environment(AppModel.self) private var model

    var body: some View {
        let inbox = model.inbox
        InboxMessageView(message: message, open: message.id == inbox.openQuestion?.id, text: inbox.openText[message.id],
                         answered: inbox.openAnswers[message.id])
            .modifier(InboxColumn(probe: .message(message.id)))
            .modifier(InboxRowProbe.Mark(id: message.id))
    }
}

/// For offscreen tests: where each mounted message row sits in the conversation's visible area, and how many
/// scrolls the conversation issued. The rows write it from a geometry callback into a static that no view reads, so
/// the writes invalidate nothing. Release builds leave the rows unmarked.
@MainActor enum InboxRowProbe {
    #if DEBUG
    /// Each mounted row's frame in the scroll view's visible coordinates, by message id: `minY` 0 is the top.
    static var frames: [String: CGRect] = [:]
    static var scrolls = 0
    #endif

    struct Mark: ViewModifier {
        let id: String

        func body(content: Content) -> some View {
            #if DEBUG
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView) } action: { InboxRowProbe.frames[id] = $0 }
                .onDisappear { InboxRowProbe.frames[id] = nil }
            #else
            content
            #endif
        }
    }
}

/// Keeps the conversation at its newest message while he is there: content that grows keeps its bottom in view,
/// and once he scrolls up, new messages leave his place alone. Only his own scrolling changes `following`; a
/// message arriving moves the content under him and is not a choice to leave the bottom. This issues no scroll.
///
/// The geometry callback writes only the unobserved tracker: it records what his scrolling decided. `following`
/// changes from a task, after an event (his scroll coming to rest, or the scroll position moving) and once the
/// geometry has held still, so no callback sets state the scroll view reads.
struct InboxFollow: ViewModifier {
    @Binding var following: Bool
    @Binding var position: ScrollPosition
    /// Space and the paging keys, from nav mode.
    var keyScrolls: TimelineKeyScrolls? = nil
    @State private var tracker = InboxFollowTracker()
    @State private var scrollEvents = 0

    func body(content: Content) -> some View {
        content
            .onChange(of: keyScrolls?.serial) { performKeyScroll() }
            .defaultScrollAnchor(following ? .bottom : .top, for: .sizeChanges)
            .onScrollGeometryChange(for: InboxScrollGeometry.self, of: InboxScrollGeometry.init) { old, new in
                tracker.note(old, new, following: following, positionedByUser: position.isPositionedByUser)
            }
            .onScrollPhaseChange { old, new in
                tracker.phase = new
                if TimelineUserScroll(from: old, to: new) == .ended { scrollEvents += 1 }
            }
            // A wheel or key move with no gesture phase still moves the position the view tracks.
            .onChange(of: position) { _, _ in scrollEvents += 1 }
            // Following changed some other way (the opening, a send): an earlier scroll's decision is stale.
            .onChange(of: following) { _, _ in tracker.decided = nil }
            // A wheel step reports its phases before its movement is laid out, so wait for the geometry to move
            // and then hold still for a frame, at most eight frames, before taking what his scrolling decided.
            .task(id: scrollEvents) {
                guard scrollEvents > 0 else { return }
                var changes = tracker.geometryChanges
                var moved = false
                for frame in 0..<8 {
                    do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                    let now = tracker.geometryChanges
                    if now != changes { moved = true }
                    else if moved || frame >= 3 { break }
                    changes = now
                }
                if let next = tracker.take(following: following), next != following { following = next }
            }
    }

    /// Moves by the key's request from where the reader is, within its content. A move that leaves the newest
    /// message stops following; one that reaches it follows again.
    private func performKeyScroll() {
        guard let keys = keyScrolls, let geometry = tracker.latest, geometry.viewport > 0 else { return }
        let target = geometry.target(of: keys.move)
        let follow = geometry.height - geometry.viewport - target < InboxScrollGeometry.bottomTolerance
        if following != follow { following = follow }
        position.scrollTo(y: target)
    }
}

/// The conversation's latest scroll geometry and what his scrolling decided about following. A reference that no
/// view body reads: writing it from the geometry callback invalidates nothing.
@MainActor final class InboxFollowTracker {
    var phase: ScrollPhase = .idle
    private(set) var geometryChanges = 0
    /// The geometry as it was last reported, for the paging keys.
    private(set) var latest: InboxScrollGeometry?
    /// Whether to follow, as his scrolling left it since `following` last changed; nil when it agrees.
    var decided: Bool?

    /// Records a change of geometry, and what it says about following when the move was his.
    func note(_ old: InboxScrollGeometry, _ new: InboxScrollGeometry, following: Bool, positionedByUser: Bool) {
        geometryChanges += 1
        latest = new
        let next = InboxScrollGeometry.following(after: old, new, was: decided ?? following, phase: phase,
                                                 positionedByUser: positionedByUser)
        decided = next == following ? nil : next
    }

    /// What his scrolling decided, once: nil when following stays as it is.
    func take(following: Bool) -> Bool? {
        defer { decided = nil }
        guard let decided, decided != following else { return nil }
        return decided
    }
}

/// What `InboxFollow` reads of the scroll view.
struct InboxScrollGeometry: Equatable {
    var offset: CGFloat
    var height: CGFloat
    var viewport: CGFloat

    init(offset: CGFloat, height: CGFloat, viewport: CGFloat) {
        self.offset = offset; self.height = height; self.viewport = viewport
    }

    init(_ geometry: ScrollGeometry) {
        self.init(offset: geometry.contentOffset.y, height: geometry.contentSize.height, viewport: geometry.containerSize.height)
    }

    /// How close to the end counts as at the newest message.
    static let bottomTolerance: CGFloat = 32

    /// At the newest message, within a few points.
    var nearBottom: Bool { height - offset - viewport < Self.bottomTolerance }

    /// The offset a key's move scrolls to from here, within the content.
    func target(of move: TimelineKeyScrolls.Move) -> CGFloat {
        let last = max(0, height - viewport)
        switch move {
        case .top: return 0
        case .points(let distance): return min(max(0, offset + distance), last)
        case .pages(let fraction): return min(max(0, offset + fraction * viewport), last)
        }
    }

    /// Whether to keep following after the geometry moved from `old` to `new`. He scrolled when the scroll view is
    /// in a gesture or its momentum, or when the position is his and the content and viewport kept their size (a
    /// wheel or key move, which has no gesture phase); then following is whether he ended at the bottom.
    static func following(after old: Self, _ new: Self, was: Bool, phase: ScrollPhase, positionedByUser: Bool) -> Bool {
        let scrolled = phase == .interacting || phase == .decelerating
            || (positionedByUser && old.height == new.height && old.viewport == new.viewport)
        return scrolled ? new.nearBottom : was
    }
}

/// The reading column, applied per row so the scroll targets span the full width, as `ReadingColumn` does for the
/// session timeline.
private struct InboxColumn: ViewModifier {
    var probe: InboxColumnProbe.Target? = nil

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: Theme.chatMaxWidth, alignment: .leading)
            .modifier(InboxColumnProbe(target: probe))
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity)
    }
}

/// Records inbox frames during offscreen layout tests.
struct InboxColumnProbe: ViewModifier {
    enum Target: Hashable {
        case indexRow(String), message(String), messageText(String), replyBox
        case coFounderSectionTitle, coFounderReaderNote
    }

    let target: Target?
    #if DEBUG
    static var recording = false
    static var frames: [Target: CGRect] = [:]
    #endif

    func body(content: Content) -> some View {
        #if DEBUG
        if Self.recording, let target {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { Self.frames[target] = $0 }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// One message. His sit on the right and everyone else's on the left, each side in its own tint, as in a messaging
/// app; a sender that is not a seat, such as a health read, sits left too. A card's question keeps its full-width
/// layout.
private struct InboxMessageView: View {
    let message: InboxMessage
    /// The card question still waiting for his answer.
    let open: Bool
    /// The message's text with its Markdown parsed and its file paths linked, from the store.
    let text: AttributedString?
    /// The option this answer of his chose, from the store.
    let answered: InboxOption?
    @Environment(AppModel.self) private var model

    var body: some View {
        if !message.options.isEmpty {
            content
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            // The bubble fits its text and leaves at least 80 points open on the far side.
            let mine = message.isFromOwner
            VStack(alignment: mine ? .trailing : .leading, spacing: 3) {
                content
                    // A seat's text starts at the session timeline's 4-point row inset.
                    .padding(.leading, mine ? 12 : 4)
                    .padding(.trailing, 12)
                    .padding(.vertical, 9)
                    .background(mine ? Theme.surface2 : Theme.surface1, in: RoundedRectangle(cornerRadius: 12))
                if mine, let receipt = message.receipt { InboxReceiptMark(receipt: receipt) }
            }
            .padding(mine ? .leading : .trailing, 80)
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(message.isFromOwner ? String(localized: "You", bundle: AppBuild.resources) : message.from)
                    .font(.ui(size: 13, weight: .medium))
                if let at = message.at { InboxTime(date: at).font(.ui(size: 11)).foregroundStyle(Theme.muted) }
                if let label = message.delivery?.sentLabel {
                    Text(label).font(.ui(size: 11)).foregroundStyle(Theme.muted)
                }
            }
            if !message.text.isEmpty {
                Text(text ?? AttributedString(message.text)).font(.ui(size: Theme.content)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(InboxColumnProbe(target: .messageText(message.id)))
            }
            if !message.options.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(message.options, id: \.n) { o in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("\(o.n)").font(.ui(size: Theme.content, weight: .medium))
                                .foregroundStyle(open ? Theme.accent : Theme.muted).frame(width: 18, alignment: .trailing)
                            Text(o.text).font(.ui(size: Theme.content)).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            if let r = message.recommendation, !r.isEmpty {
                Text("\(message.from) recommends: \(r)").font(.ui(size: Theme.content)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let a = message.answer {
                Text(answered.map { String(localized: "Answered \(a): \($0.text)", bundle: AppBuild.resources) }
                     ?? String(localized: "Answered \(a)", bundle: AppBuild.resources))
                    .font(.ui(size: 12, weight: .medium)).foregroundStyle(Theme.accent)
            }
            ForEach(message.files, id: \.self) { f in
                Button { model.openInboxFile(f) } label: {
                    Label(f, systemImage: "arrow.turn.down.right").font(.ui(size: 12)).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain).foregroundStyle(Theme.accentBright)
                .help("Open as a file tab")
            }
        }
    }
}

/// Under a message of his: "waiting" while the daemon holds it for the seat's turn to end, "seen" and the time
/// once it entered the seat's session. A message without the field has no mark.
private struct InboxReceiptMark: View {
    let receipt: InboxReceipt

    var body: some View {
        HStack(spacing: 4) {
            switch receipt {
            case .waiting:
                Text("waiting")
            case .seen(let at):
                Text("seen")
                InboxTime(date: at)
            }
        }
        .font(.ui(size: 11)).foregroundStyle(Theme.muted)
        .padding(.horizontal, 4)
    }
}

extension InboxDelivery {
    /// The Send button's title, and the delivery menu's item, for this delivery.
    var buttonTitle: String {
        switch self {
        case .steer: String(localized: "Send", bundle: AppBuild.resources)
        case .queue: String(localized: "Send when it's free", bundle: AppBuild.resources)
        case .interrupt: String(localized: "Interrupt", bundle: AppBuild.resources)
        }
    }

    /// What the delivery does, in the Send button's tooltip.
    var explanation: String {
        switch self {
        case .steer: String(localized: "The seat sees it within seconds and keeps working", bundle: AppBuild.resources)
        case .queue: String(localized: "Held until the seat's turn ends", bundle: AppBuild.resources)
        case .interrupt: String(localized: "Stops the seat's work and starts on this", bundle: AppBuild.resources)
        }
    }

    /// How a sent message of his went, beside its time; nothing for the default.
    var sentLabel: String? {
        switch self {
        case .steer: nil
        case .queue: String(localized: "queued", bundle: AppBuild.resources)
        case .interrupt: String(localized: "interrupted the turn", bundle: AppBuild.resources)
        }
    }
}

/// The Send button with the delivery picked beside it, then "Close after sending".
private struct InboxSendControl: View {
    @Binding var delivery: InboxDelivery
    @Binding var closeAfterSending: Bool
    let enabled: Bool
    let busy: Bool
    var focus: FocusState<InboxFocus?>.Binding
    let send: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button(action: send) { Text(delivery.buttonTitle).font(.ui(size: 13, weight: .medium)) }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent).tint(delivery == .interrupt ? Theme.destructive : Theme.accent)
                .disabled(!enabled || busy)
                .help(delivery.explanation + " " + String(localized: "Return or Command-Return to send. Shift-Return for a new line.", bundle: AppBuild.resources))
                .focusable()
                .focused(focus, equals: .send)
            Menu {
                ForEach(InboxDelivery.allCases, id: \.self) { d in
                    Button { delivery = d } label: {
                        if d == delivery { Label(d.buttonTitle, systemImage: "checkmark") } else { Text(d.buttonTitle) }
                    }
                }
            } label: {
                Image(systemName: "chevron.down").font(.ui(size: 10, weight: .semibold))
            }
            .menuStyle(.button).menuIndicator(.hidden).fixedSize()
            .help("How it reaches the seat")
            .accessibilityLabel("Delivery")
            .focusable()
            .focused(focus, equals: .delivery)
            Toggle("Close after sending", isOn: $closeAfterSending)
                .toggleStyle(.checkbox)
                .help("Also close the conversation; the seat is told to reply only if something is unfinished")
                .padding(.leading, 8)
                .focusable()
                .focused(focus, equals: .closeAfterSending)
        }
    }
}

/// A multi-line text box with a placeholder.
private struct InboxTextBox: View {
    @Binding var text: String
    let placeholder: String
    var focus: FocusState<InboxFocus?>.Binding
    var minHeight: CGFloat = 64
    let send: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder).font(.ui(size: Theme.base)).foregroundStyle(Theme.extraMuted)
                    .padding(.horizontal, 5).padding(.vertical, 8).allowsHitTesting(false)
            }
            TextEditor(text: $text)
                .font(.ui(size: Theme.base))
                .scrollContentBackground(.hidden)
                .padding(.vertical, 8)
                .focused(focus, equals: .text)
                .onKeyPress(keys: [.return], phases: [.down, .repeat]) { key in
                    // Leave Shift-Return and marked text to the editor, as the session composer does.
                    guard !key.modifiers.contains(.shift), !inputMethodComposing() else { return .ignored }
                    send()
                    return .handled
                }
        }
        .frame(minHeight: minHeight, maxHeight: 200)
        .padding(.horizontal, 6)
        .background(Theme.surface1, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.borderAccent))
    }
}

extension View {
    /// The detail pane's keyboard, the same whatever the system's keyboard navigation setting: Tab and Shift+Tab
    /// walk `order` and wrap around, Tab in the text box moves on instead of typing a tab, Space presses the focused
    /// control, and the up and down arrows move a focused pop-up's choice. `press` and `step` return false for a
    /// control they leave alone, so the key reaches it as usual.
    ///
    /// `focused` is the focus as the view's body read it. The handlers use it rather than reading `focus`, which
    /// in a handler gives the value from the last time the body ran; reading it in the body is what makes the body
    /// run again when focus moves.
    func inboxKeyboard(_ focus: FocusState<InboxFocus?>.Binding, focused: InboxFocus?, order: [InboxFocus],
                       press: @escaping (InboxFocus) -> Bool, step: @escaping (InboxFocus, Int) -> Bool) -> some View {
        // Shift+Tab arrives as the back-tab character.
        onKeyPress(keys: [.tab, KeyEquivalent("\u{19}")], phases: [.down, .repeat]) { key in
            let backward = key.modifiers.contains(.shift) || key.key == KeyEquivalent("\u{19}")
            focus.wrappedValue = InboxTabOrder.next(after: focused, in: order, backward: backward)
            return .handled
        }
        .onKeyPress(.space) {
            guard let target = focused, press(target) else { return .ignored }
            return .handled
        }
        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
            guard let target = focused, step(target, key.key == .upArrow ? -1 : 1) else { return .ignored }
            return .handled
        }
    }
}

extension View {
    /// The detail pane's part in single-key navigation: while a control has the keyboard (it reached it with Tab),
    /// the window's nav keys stay off, and r from nav mode puts the keyboard in the reply box.
    func inboxNavKeys(_ focus: FocusState<InboxFocus?>.Binding, focused: InboxFocus?) -> some View {
        modifier(InboxNavKeys(focus: focus, focused: focused))
    }
}

private struct InboxNavKeys: ViewModifier {
    var focus: FocusState<InboxFocus?>.Binding
    let focused: InboxFocus?
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content
            .onChange(of: focused, initial: true) { _, now in
                model.keyboard.controlHoldsKeys = NavKeys.controlHoldsKeys(now)
            }
            .onDisappear { model.keyboard.controlHoldsKeys = false }
            .onReceive(NotificationCenter.default.publisher(for: .focusInboxReply)) { _ in focus.wrappedValue = .text }
    }
}

// MARK: Write

struct InboxWriteView: View {
    @Environment(AppModel.self) private var model
    @FocusState private var focus: InboxFocus?

    var body: some View {
        @Bindable var inbox = model.inbox
        // Read here so the view redraws when focus moves and its key handlers see where it is now.
        let focused = focus
        VStack(alignment: .leading, spacing: 12) {
            Text("New message").font(.ui(size: 17, weight: .medium))
            // The pop-up keeps its own width; a wider frame around it would centre it and leave space before "To".
            Picker("To", selection: field(\.seat)) {
                Text("Choose a seat").tag("")
                ForEach(model.inbox.list.seats) { s in Text(s.name).tag(s.name) }
            }
            .focusable()
            .focused($focus, equals: .to)
            TextField("Subject", text: field(\.subject)).textFieldStyle(.roundedBorder).font(.ui(size: Theme.base))
                .focused($focus, equals: .subject)
            InboxTextBox(text: field(\.text), placeholder: String(localized: "Message", bundle: AppBuild.resources),
                         focus: $focus, minHeight: 160, send: send)
            HStack(spacing: 10) {
                InboxSendControl(delivery: $inbox.delivery, closeAfterSending: $inbox.closeAfterSending,
                                 enabled: hasMessage, busy: model.inbox.busy, focus: $focus) { send() }
                Button("Discuss…") { startDiscussion() }
                    .disabled(trimmedSubject.isEmpty)
                    .help("Start a discussion about this subject without writing to a seat")
                    .focusable()
                    .focused($focus, equals: .discuss)
                Spacer()
            }
            Spacer()
        }
        .padding(.vertical, 20)
        .modifier(InboxColumn())
        .inboxKeyboard($focus, focused: focused,
                       order: InboxTabOrder.write(canSend: hasMessage && !model.inbox.busy, canDiscuss: !trimmedSubject.isEmpty),
                       press: press, step: step)
        .inboxNavKeys($focus, focused: focused)
        // The form opens with the keyboard in To, and ⌘N puts it back there while the form is shown.
        .onAppear { focus = .to }
        .onChange(of: model.inbox.newMessageRequests) { focus = .to }
    }

    private var draft: InboxNewMessageDraft { model.inbox.drafts.newMessage }

    /// One field of the form, kept as the new message draft.
    private func field(_ key: WritableKeyPath<InboxNewMessageDraft, String>) -> Binding<String> {
        let drafts = model.inbox.drafts
        return Binding(get: { drafts.newMessage[keyPath: key] }, set: { value in
            var changed = drafts.newMessage
            changed[keyPath: key] = value
            drafts.setNewMessage(changed)
        })
    }

    private var trimmedSubject: String { draft.subject.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var hasMessage: Bool {
        !draft.seat.isEmpty && !trimmedSubject.isEmpty && !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var seatChoices: [String] { [""] + model.inbox.list.seats.map(\.name) }

    private func startDiscussion() {
        model.inbox.discussing = .subject(trimmedSubject, seat: draft.seat.isEmpty ? nil : draft.seat, text: draft.text)
    }

    /// Space on a focused control: presses a button or the checkbox, or moves a pop-up to its next choice.
    private func press(_ target: InboxFocus) -> Bool {
        switch target {
        case .to: field(\.seat).wrappedValue = cycledChoice(seatChoices, from: draft.seat, by: 1)
        case .delivery: model.inbox.delivery = cycledChoice(InboxDelivery.allCases, from: model.inbox.delivery, by: 1)
        case .closeAfterSending: model.inbox.closeAfterSending.toggle()
        case .send: if hasMessage && !model.inbox.busy { send() } else { return false }
        case .discuss: if trimmedSubject.isEmpty { return false } else { startDiscussion() }
        case .subject, .text, .done, .option: return false
        }
        return true
    }

    /// The arrow keys on a focused pop-up move its choice.
    private func step(_ target: InboxFocus, by offset: Int) -> Bool {
        switch target {
        case .to: field(\.seat).wrappedValue = cycledChoice(seatChoices, from: draft.seat, by: offset)
        case .delivery: model.inbox.delivery = cycledChoice(InboxDelivery.allCases, from: model.inbox.delivery, by: offset)
        default: return false
        }
        return true
    }

    private func send() {
        guard hasMessage, !model.inbox.busy, !inputMethodComposing(), let client = model.inboxClient() else { return }
        Task { _ = await model.inbox.write(client: client) }
    }
}

// MARK: Discuss

/// Picks the discussion's provider, model and thinking level (Fable 5.2 at high by default), then starts it.
private struct DiscussSheet: View {
    let source: DiscussSource
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var choice: DiscussChoice?
    @State private var starting = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Discuss: \(source.subject)").font(.ui(size: 15, weight: .medium)).lineLimit(2)
            Text("Starts a new session on the model you pick. The seat is not interrupted.")
                .font(.ui(size: 12)).foregroundStyle(Theme.muted)
            if let host = model.inboxHost, let choice {
                HStack(spacing: 8) {
                    providerMenu(host, selected: choice.provider)
                    ModelMenu(host: host, provider: choice.provider, cwd: "", selection: choice.model) {
                        self.choice?.model = $0
                        self.choice?.thinking = nil
                    }
                    ThinkingMenu(host: host, provider: choice.provider, model: choice.model, selection: choice.thinking) {
                        self.choice?.thinking = $0
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
            if let error { Text(error).font(.ui(size: 12)).foregroundStyle(Theme.destructive) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start discussion") { start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(starting || choice == nil)
            }
        }
        .padding(20)
        .frame(width: 480)
        .task {
            guard let host = model.inboxHost else { return }
            if host.providers.isEmpty { await host.loadProviders(cwd: nil) }
            if choice == nil { choice = DiscussChoice.defaultChoice(providers: host.providers) }
        }
    }

    private func providerMenu(_ host: HostStore, selected: String) -> some View {
        let providers = host.providers.filter { $0["enabled"]?.boolValue != false }
        let label = providers.first { $0["provider"]?.stringValue == selected }?["label"]?.stringValue ?? selected
        return Menu {
            ForEach(providers, id: \.self) { p in
                let id = p["provider"]?.stringValue ?? ""
                Button { choice = DiscussChoice(provider: id, model: nil, thinking: nil) } label: {
                    if id == selected { Label(p["label"]?.stringValue ?? id, systemImage: "checkmark") } else { Text(p["label"]?.stringValue ?? id) }
                }
            }
        } label: {
            ControlLabel(systemImage: "cpu", title: label)
        }
        .controlMenuStyle()
    }

    private func start() {
        guard let choice else { return }
        starting = true
        error = nil
        Task {
            do {
                try await model.startDiscussion(source, choice: choice)
                dismiss()
            } catch {
                self.error = "\(error)"
            }
            starting = false
        }
    }
}
#endif
