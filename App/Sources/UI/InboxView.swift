// The inbox (Mac only): one pane for the index, reader and new message form, with a shared reading column.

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
        page
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.surface0)
            .environment(\.openURL, links.action)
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

/// The inbox shows what waits on the owner, then the dimmed co-founder section. Archive shows the closed
/// conversations and those waiting on a seat, all of them or only mail without a response.
private struct InboxIndexView: View {
    @Environment(AppModel.self) private var model
    @FocusState private var filterFocused: Bool

    var body: some View {
        @Bindable var inbox = model.inbox
        let index = model.inboxGroups.index
        let done = model.inbox.showDone
        let drafts = model.inbox.drafts.conversationsWithDrafts
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                listButton(showsDone: false, selected: !done)
                listButton(showsDone: true, selected: done)
                if done {
                    Picker("Archive", selection: $inbox.archiveFilter) {
                        Text("All").tag(InboxArchiveFilter.all)
                        Text("No response").tag(InboxArchiveFilter.noResponse)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .help("No response: mail you wrote last that no seat has answered")
                }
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
                            InboxIndexRowView(row: row, dimmed: false,
                                              draft: row.conversationId.map { drafts.contains($0) } ?? false)
                        }
                        if !index.withCoFounder.isEmpty {
                            if !index.waiting.isEmpty {
                                Rectangle().fill(Theme.borderAccent.opacity(0.5)).frame(height: 1)
                                    .padding(.vertical, 6)
                            }
                            Text("With John").font(.ui(size: 12)).foregroundStyle(Theme.muted)
                                .padding(.vertical, 6)
                                .modifier(InboxColumn(probe: .coFounderSectionTitle))
                            ForEach(index.withCoFounder) { row in
                                InboxIndexRowView(row: row, dimmed: true,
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
        inboxEmptyText(filtered: !model.inbox.filter.isEmpty, done: done, archiveFilter: model.inbox.archiveFilter)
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

/// One row of the index. A conversation shows its subject, seat and last words; a session waiting on him shows its
/// question.
private struct InboxIndexRowView: View {
    let row: InboxIndexRow
    let dimmed: Bool
    let draft: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Button { model.openInboxRow(row) } label: {
                HStack(alignment: .top, spacing: 4) {
                    InboxMarks(waitingOnYou: row.waitingOnYou, card: row.card).padding(.top, 2)
                    InboxIndexRowContent(row: row, draft: draft)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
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
    /// The measured size of each message's text, kept while the conversation is open so a row the lazy stack
    /// lets go of, or measures again for its estimates, lays out nothing it has laid out at that width before.
    @State private var textSizes = InboxTextSizes()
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
                            InboxMessageRows(messages: older, textSizes: textSizes).equatable()
                        }
                    }
                    InboxMessageRows(messages: newer, textSizes: textSizes).equatable()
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
        // does. The index then replaces the reader (`InboxModel.afterSend`). The draft is empty after a send, so
        // nothing is lost. A failed send counts nothing and keeps the box focused.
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
        .inboxKeyboard($focus, focused: focused, order: tabOrder(question: question), press: press, step: { _, _ in false })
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

    /// Space on a focused control presses it.
    private func press(_ target: InboxFocus) -> Bool {
        switch target {
        case .option(let n): answer(n)
        case .send: if canSend { reply() } else { return false }
        case .done: close()
        case .to, .subject, .text: return false
        }
        return true
    }

    private func composer(question: InboxMessage?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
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
                InboxSendButton(enabled: canSend, busy: model.inbox.busy, focus: $focus) { reply() }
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

    /// The conversation's one programmatic scroll, to the bottom marker. It is issued from an event (the opening,
    /// a send), never from a layout or geometry callback.
    private func scrollToNewest() {
        #if DEBUG
        InboxRowProbe.scrolls += 1
        #endif
        following = true
        position.scrollTo(id: Self.bottomID, anchor: .bottom)
    }

    /// Sends the reply box; the conversation then closes into Archive and the index shows.
    private func reply() {
        guard canSend, !inputMethodComposing() else { return }
        model.sendFromInbox { await $0.reply(client: $1) }
    }

    private func answer(_ n: Int) {
        model.answerInboxCard(n)
    }

    /// The Archive button and e both close the conversation and return to the list.
    private func close() {
        model.archiveInboxConversation()
    }
}

/// Each message's text as the reader draws it, and its size at each width, kept while the conversation is open.
/// The text draws in an AppKit text view (`InboxMessageText`), which draws only the lines on screen and keeps its
/// layout between frames. SwiftUI's `Text` drew the whole message into one layer at every new width and measured it
/// by laying the whole string out again, so a resize across a long conversation spent most of a second there.
///
/// The sizes come from one TextKit layout kept per message, set up as the text view sets up its own (TextKit 1, no
/// line fragment padding, no font leading), so a size is the one the view draws at. The lazy stack of older
/// messages asks every row again for its estimates when the width changes, and the stacks around a row ask for its
/// ideal width as well as its size at the width they offer. A width that breaks every line where a kept layout did
/// costs a lookup; a new width is laid out for every message at once, across the cores.
@MainActor final class InboxTextSizes {
    /// Which text an entry holds: a message keeps its text once sent, and its parsed text replaces the plain text
    /// it shows until the parse arrives.
    struct Key: Hashable {
        let id: String
        let parsed: Bool
        let fontSize: CGFloat
    }

    /// One message's TextKit stack and the layouts it made. A text storage and layout manager that no view uses
    /// can run on any thread; an entry is used by one thread at a time, the main actor or one worker of
    /// `layOut(_:width:)` while the main actor waits for it.
    private final class Entry: @unchecked Sendable {
        let text: NSAttributedString
        private let storage = NSTextStorage()
        private let layout = NSLayoutManager()
        private let container = NSTextContainer(size: .zero)
        /// Layouts made, newest last; an infinite width holds the ideal size.
        private var measured: [Measured] = []

        init(text: NSAttributedString) {
            self.text = text
            inboxTextKit(storage, layout, container)
            storage.setAttributedString(text)
        }

        /// The size at `width` if a kept layout breaks every line there.
        func held(at width: CGFloat) -> CGSize? {
            measured.last(where: { $0.holds(at: width) })?.size
        }

        /// Lays the text out at `width` unless a kept layout holds there, and returns the layouts it made.
        func layOut(width: CGFloat) -> Int {
            if held(at: width) != nil { return 0 }
            // SwiftUI follows a fractional width with the whole point above it. One layout at the whole point
            // answers both when its widest line fits the fractional width too.
            if measure(width: width.isFinite ? ceil(width) : width).holds(at: width) { return 1 }
            measure(width: width)
            return 2
        }

        @discardableResult private func measure(width: CGFloat) -> Measured {
            container.containerSize = CGSize(width: width.isFinite ? width : .greatestFiniteMagnitude,
                                             height: .greatestFiniteMagnitude)
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container)
            let made = Measured(width: width, widestLine: used.width,
                                size: CGSize(width: ceil(used.width), height: ceil(used.height)))
            if measured.count >= InboxTextSizes.maximumLayouts { measured.removeFirst() }
            measured.append(made)
            return made
        }
    }

    /// One layout: the width offered, the widest line it made, and the size it answered.
    struct Measured {
        let width: CGFloat
        let widestLine: CGFloat
        let size: CGSize

        /// Whether a layout at `offered` breaks every line where this one did. TextKit fills each line in turn with
        /// what fits, so a width no wider than this one's, and no narrower than its widest line, still fits every
        /// line and still has no room for the word that went to the next.
        func holds(at offered: CGFloat) -> Bool {
            offered == width || (widestLine <= offered && offered <= width)
        }
    }

    /// The most messages kept; a conversation with more starts over.
    static let maximumMessages = 400
    /// The most layouts kept per message: enough for a drag back and forth over the same widths.
    nonisolated static let maximumLayouts = 16
    private var entries: [Key: Entry] = [:]
    #if DEBUG
    /// Text layouts made, for tests.
    private(set) var layouts = 0
    #endif

    private func entry(_ text: AttributedString, key: Key) -> Entry {
        if let held = entries[key] { return held }
        if entries.count >= Self.maximumMessages { entries.removeAll(keepingCapacity: true) }
        let entry = Entry(text: inboxDrawnText(text, fontSize: key.fontSize))
        entries[key] = entry
        return entry
    }

    /// The message's text for the text view; the same object on every pass, so the view applies nothing again.
    func drawnText(of text: AttributedString, key: Key) -> NSAttributedString {
        entry(text, key: key).text
    }

    /// The size of this message's text at `width`, or its ideal size for an infinite width.
    func size(of text: AttributedString, key: Key, width: CGFloat) -> CGSize {
        let entry = entry(text, key: key)
        if let held = entry.held(at: width) { return held }
        // The lazy stack asks every message for a new width in the same pass, so every message the conversation
        // holds is laid out at it now, each on its own core; the main actor waits for the slowest. This walks the
        // conversation because the stack will.
        let made = Self.layOut(Array(entries.values), width: width)
        #if DEBUG
        layouts += made
        #endif
        return entry.held(at: width)!
    }

    /// Lays each entry out at `width` across the cores and returns the layouts made.
    private nonisolated static func layOut(_ entries: [Entry], width: CGFloat) -> Int {
        let made = UnsafeMutableBufferPointer<Int>.allocate(capacity: entries.count)
        defer { made.deallocate() }
        DispatchQueue.concurrentPerform(iterations: entries.count) { index in
            made[index] = entries[index].layOut(width: width)
        }
        return made.reduce(0, +)
    }
}

/// Connects a TextKit 1 stack set up as `Text` sets its lines: no line fragment padding and no font leading.
func inboxTextKit(_ storage: NSTextStorage, _ layout: NSLayoutManager, _ container: NSTextContainer) {
    layout.usesFontLeading = false
    container.lineFragmentPadding = 0
    storage.addLayoutManager(layout)
    layout.addTextContainer(container)
}

/// The message text as the reader draws it, attribute for attribute what SwiftUI's `Text` drew from the parsed
/// Markdown: the reader's face at its size in the primary label colour, bold and italic where the Markdown asks
/// for them, links in the accent colour and struck-through text struck through. The reader's face is monospaced,
/// so inline code keeps it, as it did in `Text`.
func inboxDrawnText(_ text: AttributedString, fontSize: CGFloat) -> NSAttributedString {
    let regular = AppFont.platform(size: fontSize)
    let bold = AppFont.platform(size: fontSize, weight: .bold)
    let label = NSColor.labelColor
    let accent = NSColor(Color.accentColor)
    let result = NSMutableAttributedString(string: String(text.characters),
                                           attributes: [.font: regular, .foregroundColor: label])
    var location = 0
    for run in text.runs {
        let length = text[run.range].characters.reduce(0) { $0 + $1.utf16.count }
        let range = NSRange(location: location, length: length)
        let intent = run.inlinePresentationIntent ?? []
        let strong = intent.contains(.stronglyEmphasized)
        let emphasized = intent.contains(.emphasized)
        if strong || emphasized {
            var font = strong ? bold : regular
            if emphasized { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            result.addAttribute(.font, value: font, range: range)
        }
        if intent.contains(.strikethrough) {
            result.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        }
        if let link = run.link {
            result.addAttributes([.link: link, .foregroundColor: accent], range: range)
        }
        location += length
    }
    return result
}

/// A message's text in a read-only, selectable AppKit text view, placed at the size `InboxTextFrame` measured.
struct InboxMessageText: NSViewRepresentable {
    let text: NSAttributedString
    let openLink: (URL) -> Void

    func makeNSView(context: Context) -> InboxMessageTextHost { InboxMessageTextHost() }

    func updateNSView(_ host: InboxMessageTextHost, context: Context) {
        host.openLink = openLink
        host.show(text)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView host: InboxMessageTextHost, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}

/// Holds the message's text view. Making a read-only text view activates the input method and runs a nested run
/// loop, so the view is made after SwiftUI's update and layout pass returns, as the session's reply text is.
final class InboxMessageTextHost: NSView, NSTextViewDelegate {
    var openLink: (URL) -> Void = { _ in }
    private var text: NSAttributedString?
    private(set) var textView: NSTextView?

    init() {
        super.init(frame: .zero)
        DispatchQueue.main.async { [weak self] in self?.installTextView() }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ text: NSAttributedString) {
        guard text !== self.text else { return }
        self.text = text
        textView?.textStorage?.setAttributedString(text)
    }

    private func installTextView() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: bounds.width, height: .greatestFiniteMagnitude))
        inboxTextKit(storage, layout, container)
        // The view's size comes from `InboxTextSizes`, so it lays out when it draws and not in idle time. Its layout
        // stays contiguous: a text view that lays out part of its text corrects the enclosing scroll view's position
        // as it refines its estimates, which moves the reader off the newest message.
        layout.backgroundLayoutEnabled = false
        let view = InboxMessageTextView(frame: bounds, textContainer: container)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        view.selectedTextAttributes = [.backgroundColor: NSColor(Theme.textSelection)]
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width, .height]
        view.delegate = self
        if let text { storage.setAttributedString(text) }
        addSubview(view)
        textView = view
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL else { return false }
        openLink(url)
        return true
    }
}

/// Clears its selection when it loses focus, as selected `Text` did. Takes its width from its frame when it is
/// about to draw, so a message off screen lays out nothing while the window is resized.
private final class InboxMessageTextView: NSTextView {
    override func viewWillDraw() {
        if let container = textContainer, container.size.width != bounds.width {
            container.size = CGSize(width: bounds.width, height: .greatestFiniteMagnitude)
        }
        super.viewWillDraw()
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { setSelectedRange(NSRange(location: 0, length: 0)) }
        return resigned
    }
}

/// Sizes the message text from the conversation's kept measurements and places its text view in that size.
struct InboxTextFrame: Layout {
    let sizes: InboxTextSizes
    let text: AttributedString
    let key: InboxTextSizes.Key

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // No width offered asks for the ideal size, kept under an infinite width.
        let width = proposal.width ?? .infinity
        guard width > 0 else { return .zero }
        return MainActor.assumeIsolated { sizes.size(of: text, key: key, width: width) }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// A run of the open conversation's messages, compared by value. A keystroke in the reply box and each scroll step
/// run the conversation's `body` again, and a message arriving changes only the newer run, so the older messages'
/// run is left alone and their lazy stack keeps the height it estimated. Updated, the stack estimated its rows
/// again: everything below it moved, at an unchanged offset, by 119 points when a message arrived and by hundreds
/// to thousands on a wheel step, so he lost his place.
private struct InboxMessageRows: View, Equatable {
    let messages: ArraySlice<InboxMessage>
    let textSizes: InboxTextSizes

    nonisolated static func == (a: Self, b: Self) -> Bool { a.messages == b.messages && a.textSizes === b.textSizes }

    var body: some View {
        ForEach(messages) { m in
            InboxMessageRow(message: m, textSizes: textSizes)
        }
    }
}

/// One message row, with what the store derived for it: its parsed text, whether it is the open card question, and
/// the option his answer chose.
private struct InboxMessageRow: View {
    let message: InboxMessage
    let textSizes: InboxTextSizes
    @Environment(AppModel.self) private var model

    var body: some View {
        let inbox = model.inbox
        InboxMessageView(message: message, open: message.id == inbox.openQuestion?.id, text: inbox.openText[message.id],
                         answered: inbox.openAnswers[message.id], textSizes: textSizes)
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
        case ownerSectionTitle, seatsSectionTitle, coFounderSectionTitle, coFounderReaderNote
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
    /// The conversation's measured text sizes.
    let textSizes: InboxTextSizes
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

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
            }
            if !message.text.isEmpty {
                let shown = text ?? AttributedString(message.text)
                let key = InboxTextSizes.Key(id: message.id, parsed: text != nil, fontSize: Theme.content)
                InboxTextFrame(sizes: textSizes, text: shown, key: key) {
                    InboxMessageText(text: textSizes.drawnText(of: shown, key: key), openLink: { openURL($0) })
                }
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

/// The Send button. Every send joins the seat's running turn and moves the conversation to Archive.
private struct InboxSendButton: View {
    let enabled: Bool
    let busy: Bool
    var focus: FocusState<InboxFocus?>.Binding
    let send: () -> Void

    var body: some View {
        Button(action: send) { Text("Send").font(.ui(size: 13, weight: .medium)) }
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.borderedProminent).tint(Theme.accent)
            .disabled(!enabled || busy)
            .help(String(localized: "The seat sees it within seconds and keeps working", bundle: AppBuild.resources) + " "
                  + String(localized: "Return or Command-Return to send. Shift-Return for a new line.", bundle: AppBuild.resources))
            .focusable()
            .focused(focus, equals: .send)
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
        // Read here so the view redraws when focus moves and its key handlers see where it is now.
        let focused = focus
        VStack(alignment: .leading, spacing: 12) {
            Text("New message").font(.ui(size: 17, weight: .medium))
            // The pop-up keeps its own width; a wider frame around it would centre it and leave space before "To".
            Picker("To", selection: field(\.seat)) {
                inboxSeatChoices(model.inbox.list.seats)
            }
            .focusable()
            .focused($focus, equals: .to)
            TextField("Subject", text: field(\.subject)).textFieldStyle(.roundedBorder).font(.ui(size: Theme.base))
                .focused($focus, equals: .subject)
            InboxTextBox(text: field(\.text), placeholder: String(localized: "Message", bundle: AppBuild.resources),
                         focus: $focus, minHeight: 160, send: send)
            HStack(spacing: 10) {
                InboxSendButton(enabled: hasMessage, busy: model.inbox.busy, focus: $focus) { send() }
                Spacer()
            }
            Spacer()
        }
        .padding(.vertical, 20)
        .modifier(InboxColumn())
        .inboxKeyboard($focus, focused: focused,
                       order: InboxTabOrder.write(canSend: hasMessage && !model.inbox.busy),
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

    /// Space on a focused control: presses a button, or moves the To pop-up to its next choice.
    private func press(_ target: InboxFocus) -> Bool {
        switch target {
        case .to: field(\.seat).wrappedValue = cycledChoice(seatChoices, from: draft.seat, by: 1)
        case .send: if hasMessage && !model.inbox.busy { send() } else { return false }
        case .subject, .text, .done, .option: return false
        }
        return true
    }

    /// The arrow keys on the focused To pop-up move its choice.
    private func step(_ target: InboxFocus, by offset: Int) -> Bool {
        guard target == .to else { return false }
        field(\.seat).wrappedValue = cycledChoice(seatChoices, from: draft.seat, by: offset)
        return true
    }

    /// Sends the new message; the conversation it starts closes into Archive and the index shows.
    private func send() {
        guard hasMessage, !model.inbox.busy, !inputMethodComposing() else { return }
        model.sendFromInbox { await $0.write(client: $1) }
    }
}

#endif
