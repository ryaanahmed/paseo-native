// The inbox (Mac only): the list in its groups on the left, a conversation, a card or Write on the right,
// and the sheet that starts a discussion on a picked model.

#if os(macOS)
import PaseoKit
import SwiftUI

struct InboxView: View {
    @Environment(AppModel.self) private var model
    @State private var discussing: DiscussSource?

    var body: some View {
        HStack(spacing: 0) {
            InboxListPane(groups: model.inboxGroups)
                .frame(width: 330)
                .background(Theme.surface1)
            Rectangle().fill(Theme.borderAccent).frame(width: 1)
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.surface0)
        .environment(\.inboxDiscuss, { discussing = $0 })
        .sheet(item: $discussing) { source in DiscussSheet(source: source) }
    }

    @ViewBuilder private var detail: some View {
        switch model.inbox.selection {
        case .write:
            InboxWriteView()
        case .conversation(let id):
            if let open = model.inbox.open, open.id == id {
                InboxConversationView(conversation: open).id(id)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case nil:
            Text("Pick a conversation, or write to a seat.")
                .font(.ui(size: 14)).foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

extension EnvironmentValues {
    /// Opens the discussion sheet for a conversation or a subject.
    @Entry var inboxDiscuss: (DiscussSource) -> Void = { _ in }
}

// MARK: List

private struct InboxListPane: View {
    let groups: InboxGroups
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var inbox = model.inbox
        VStack(spacing: 0) {
            HStack {
                Text("Inbox").font(.ui(size: 16, weight: .medium))
                Spacer()
                Button { model.inbox.selection = .write } label: {
                    Label("Write", systemImage: "square.and.pencil").font(.ui(size: 13))
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.inbox.selection == .write ? Theme.accent : Theme.foreground)
                .help("Write to a seat")
            }
            .padding(.horizontal, 14).frame(height: 44)
            Rectangle().fill(Theme.borderAccent).frame(height: 1)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    header(String(localized: "Waiting on you · \(groups.waitingOnYou.count + groups.prompts.count)", bundle: AppBuild.resources))
                    ForEach(groups.waitingOnYou) { c in conversationRow(c, status: nil) }
                    ForEach(groups.prompts) { p in promptRow(p) }

                    header(String(localized: "Waiting on seats · \(groups.waitingOnSeats.count)", bundle: AppBuild.resources))
                    ForEach(groups.waitingOnSeats) { c in conversationRow(c, status: model.inboxSeatStatus(c)) }

                    header(String(localized: "Discussions · \(groups.discussions.count)", bundle: AppBuild.resources))
                    ForEach(groups.discussions) { d in discussionRow(d) }

                    if !groups.closed.isEmpty {
                        Button { inbox.showClosed.toggle() } label: {
                            HStack(spacing: 6) {
                                Image(systemName: inbox.showClosed ? "chevron.down" : "chevron.right").font(.ui(size: 10, weight: .semibold))
                                Text("Closed · \(groups.closed.count)")
                            }
                            .font(.ui(size: 12, weight: .medium)).foregroundStyle(Theme.muted)
                            .padding(.horizontal, 14).padding(.top, 18).padding(.bottom, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if inbox.showClosed {
                            ForEach(groups.closed) { c in conversationRow(c, status: nil) }
                        }
                    }
                }
                .padding(.bottom, 20)
            }
            if let error = model.inbox.lastError {
                Text(error).font(.ui(size: 11)).foregroundStyle(Theme.destructive).lineLimit(2)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.ui(size: 12, weight: .medium)).foregroundStyle(Theme.muted)
            .padding(.horizontal, 14).padding(.top, 18).padding(.bottom, 6)
    }

    private func conversationRow(_ c: InboxConversation, status: InboxSeatStatus?) -> some View {
        let selected = model.inbox.selection == .conversation(c.id)
        return Button {
            Task { await model.inbox.select(c.id, client: model.inboxClient()) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: c.state == .waitingOnYou ? "circle.fill" : "circle")
                    .font(.ui(size: 8)).padding(.top, 5)
                    .foregroundStyle(c.state == .waitingOnYou ? Theme.accent : Theme.muted)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(c.seat).font(.ui(size: 13, weight: .medium)).lineLimit(1)
                        if c.kind == .card {
                            Text("Card").font(.ui(size: 10)).foregroundStyle(Theme.muted)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 4))
                        }
                        Spacer(minLength: 4)
                        if let at = c.updatedAt { InboxTime(date: at).font(.ui(size: 11)).foregroundStyle(Theme.muted) }
                    }
                    Text(c.subject).font(.ui(size: 13)).lineLimit(1)
                    if let status {
                        Text(seatStatusText(status)).font(.ui(size: 11)).foregroundStyle(Theme.muted).lineLimit(1)
                    } else if !c.snippet.isEmpty {
                        Text(c.snippet).font(.ui(size: 11)).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(selected ? Theme.selection : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func promptRow(_ p: InboxPrompt) -> some View {
        Button {
            model.open(p.ref)
            model.revealDetail += 1
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "questionmark.bubble").font(.ui(size: 12)).foregroundStyle(Theme.dotWarning).padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(p.sessionTitle).font(.ui(size: 13, weight: .medium)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(p.hostLabel).font(.ui(size: 11)).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                    Text(p.count > 1 ? String(localized: "\(p.request) and \(p.count - 1) more", bundle: AppBuild.resources) : p.request)
                        .font(.ui(size: 12)).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(p.tooltip ?? String(localized: "Open the session at its question", bundle: AppBuild.resources))
    }

    private func discussionRow(_ d: InboxDiscussion) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Button {
                model.open(d.ref)
                model.revealDetail += 1
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "bubble.left.and.bubble.right").font(.ui(size: 11))
                        .foregroundStyle(d.running ? Theme.dotRunning : Theme.muted)
                    Text(d.title.hasPrefix(SAInbox.discussTitlePrefix) ? String(d.title.dropFirst(SAInbox.discussTitlePrefix.count)) : d.title)
                        .font(.ui(size: 13)).lineLimit(1)
                    Spacer(minLength: 4)
                    if let m = d.model { Text(m).font(.ui(size: 11)).foregroundStyle(Theme.muted).lineLimit(1) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { model.closeDiscussion(d) } label: { Image(systemName: "xmark").font(.ui(size: 10, weight: .semibold)) }
                .buttonStyle(.plain).foregroundStyle(Theme.muted)
                .help("Close the discussion: archives it and its running workers")
                .accessibilityLabel("Close discussion")
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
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
    @Environment(\.inboxDiscuss) private var discuss
    @State private var text = ""
    @FocusState private var focus: InboxFocus?

    var body: some View {
        let question = openCardQuestion(conversation)
        // Read here so the view redraws when focus moves and its key handlers see where it is now.
        let focused = focus
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(conversation.subject).font(.ui(size: 17, weight: .medium)).lineLimit(2)
                HStack(spacing: 6) {
                    Text(conversation.seat)
                    if let status = model.inboxSeatStatus(conversation) { Text(verbatim: "·"); Text(seatStatusText(status)) }
                    if conversation.state == .closed { Text(verbatim: "·"); Text("closed") }
                }
                .font(.ui(size: 12)).foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            Rectangle().fill(Theme.borderAccent).frame(height: 1)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(conversation.messages) { m in
                        InboxMessageView(message: m, conversation: conversation, open: m.id == question?.id)
                    }
                }
                .padding(20)
                .frame(maxWidth: Theme.chatMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            // The message pane takes the keyboard when a card question is open, so its number keys answer it.
            .focusable()
            .focused($focus, equals: .messages)
            .focusEffectDisabled()
            .onAppear { if question != nil { focus = .messages } }

            Rectangle().fill(Theme.borderAccent).frame(height: 1)
            composer(question: question)
        }
        // Number keys answer an open card while the reply box does not have the keyboard.
        .onKeyPress(characters: .decimalDigits) { press in
            guard focused != .text, question != nil, let n = Int(press.characters), cardOption(n, in: conversation) != nil else { return .ignored }
            answer(n)
            return .handled
        }
        .inboxKeyboard($focus, focused: focused, order: tabOrder(question: question), press: press, step: step)
    }

    private var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !model.inbox.busy }

    private func tabOrder(question: InboxMessage?) -> [InboxFocus] {
        InboxTabOrder.conversation(options: question?.options.map(\.n) ?? [], canAnswer: !model.inbox.busy, canSend: canSend,
                                   canClose: conversation.state != .closed && !model.inbox.busy)
    }

    /// Space on a focused control: presses a button, or moves the delivery menu to its next choice.
    private func press(_ target: InboxFocus) -> Bool {
        switch target {
        case .option(let n): answer(n)
        case .send: if canSend { reply() } else { return false }
        case .delivery: model.inbox.delivery = cycledChoice(InboxDelivery.allCases, from: model.inbox.delivery, by: 1)
        case .discuss: discuss(.conversation(id: conversation.id, subject: conversation.subject))
        case .done: close()
        case .to, .subject, .text, .messages: return false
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
            InboxTextBox(text: $text, placeholder: question == nil
                ? String(localized: "Reply to \(conversation.seat)…", bundle: AppBuild.resources)
                : String(localized: "Reply to \(conversation.seat), or a note for your answer…", bundle: AppBuild.resources),
                focus: $focus)
            HStack(spacing: 10) {
                InboxSendControl(delivery: $inbox.delivery, enabled: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                 busy: model.inbox.busy, focus: $focus) { reply() }
                Button("Discuss…") { discuss(.conversation(id: conversation.id, subject: conversation.subject)) }
                    .help("Start a separate session about this; the seat is not interrupted")
                    .focusable()
                    .focused($focus, equals: .discuss)
                Spacer()
                if conversation.state != .closed {
                    Button("Done") { close() }
                        .help("Close the conversation")
                        .disabled(model.inbox.busy)
                        .focusable()
                        .focused($focus, equals: .done)
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private var client: InboxClient? { model.inboxClient() }

    private func reply() {
        guard let client else { return }
        let sent = text
        Task { if await model.inbox.reply(sent, client: client) { text = "" } }
    }

    private func answer(_ n: Int) {
        guard let client else { return }
        let note = text
        Task { if await model.inbox.answer(n, note: note, client: client) { text = "" } }
    }

    private func close() {
        guard let client else { return }
        Task { _ = await model.inbox.close(client: client) }
    }
}

private struct InboxMessageView: View {
    let message: InboxMessage
    let conversation: InboxConversation
    /// The card question still waiting for his answer.
    let open: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(message.isFromOwner ? String(localized: "You", bundle: AppBuild.resources) : message.from)
                    .font(.ui(size: 13, weight: .medium))
                if let at = message.at { InboxTime(date: at).font(.ui(size: 11)).foregroundStyle(Theme.muted) }
                if let d = message.delivery, d != .queue {
                    Text(d.sentLabel).font(.ui(size: 11)).foregroundStyle(Theme.muted)
                }
            }
            if !message.text.isEmpty {
                Text(inlineMarkdown(message.text)).font(.ui(size: Theme.content)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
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
                let option = conversation.messages.last { !$0.options.isEmpty }?.options.first { $0.n == a }
                Text(option.map { String(localized: "Answered \(a): \($0.text)", bundle: AppBuild.resources) }
                     ?? String(localized: "Answered \(a)", bundle: AppBuild.resources))
                    .font(.ui(size: 12, weight: .medium)).foregroundStyle(Theme.accent)
            }
            ForEach(message.files, id: \.self) { f in
                Button { model.openInboxFile(f, in: conversation) } label: {
                    Label(f, systemImage: "arrow.turn.down.right").font(.ui(size: 12)).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain).foregroundStyle(Theme.accentBright)
                .help("Open as a file tab")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Inline Markdown (code, emphasis, links) with the text's own line breaks kept.
private func inlineMarkdown(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
}

extension InboxDelivery {
    /// The Send button's title for this delivery.
    var buttonTitle: String {
        switch self {
        case .queue: String(localized: "Send", bundle: AppBuild.resources)
        case .steer: String(localized: "Send now", bundle: AppBuild.resources)
        case .interrupt: String(localized: "Interrupt and send", bundle: AppBuild.resources)
        }
    }

    /// The choice in the delivery menu, in plain words.
    var menuTitle: String {
        switch self {
        case .queue: String(localized: "Send when its turn ends", bundle: AppBuild.resources)
        case .steer: String(localized: "Send now: joins the running turn, cancels nothing", bundle: AppBuild.resources)
        case .interrupt: String(localized: "Interrupt: stops the running turn and starts on this", bundle: AppBuild.resources)
        }
    }

    /// How a sent message of his went, beside its time.
    var sentLabel: String {
        switch self {
        case .queue: String(localized: "queued", bundle: AppBuild.resources)
        case .steer: String(localized: "sent into the turn", bundle: AppBuild.resources)
        case .interrupt: String(localized: "interrupted the turn", bundle: AppBuild.resources)
        }
    }
}

/// The Send button with the delivery picked beside it. ⌘↵ sends.
private struct InboxSendControl: View {
    @Binding var delivery: InboxDelivery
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
                .help(delivery.menuTitle + " (⌘↩)")
                .focusable()
                .focused(focus, equals: .send)
            Menu {
                ForEach(InboxDelivery.allCases, id: \.self) { d in
                    Button { delivery = d } label: {
                        if d == delivery { Label(d.menuTitle, systemImage: "checkmark") } else { Text(d.menuTitle) }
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
        }
    }
}

/// A multi-line text box with a placeholder.
private struct InboxTextBox: View {
    @Binding var text: String
    let placeholder: String
    var focus: FocusState<InboxFocus?>.Binding
    var minHeight: CGFloat = 64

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

// MARK: Write

struct InboxWriteView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.inboxDiscuss) private var discuss
    @State private var seat = ""
    @State private var subject = ""
    @State private var text = ""
    @FocusState private var focus: InboxFocus?

    var body: some View {
        @Bindable var inbox = model.inbox
        // Read here so the view redraws when focus moves and its key handlers see where it is now.
        let focused = focus
        VStack(alignment: .leading, spacing: 12) {
            Text("New message").font(.ui(size: 17, weight: .medium))
            // The pop-up keeps its own width; a wider frame around it would centre it and leave space before "To".
            Picker("To", selection: $seat) {
                Text("Choose a seat").tag("")
                ForEach(model.inbox.list.seats) { s in Text(s.name).tag(s.name) }
            }
            .focusable()
            .focused($focus, equals: .to)
            TextField("Subject", text: $subject).textFieldStyle(.roundedBorder).font(.ui(size: Theme.base))
                .focused($focus, equals: .subject)
            InboxTextBox(text: $text, placeholder: String(localized: "Message", bundle: AppBuild.resources), focus: $focus, minHeight: 160)
            HStack(spacing: 10) {
                InboxSendControl(delivery: $inbox.delivery, enabled: hasMessage, busy: model.inbox.busy, focus: $focus) { send() }
                Button("Discuss…") { startDiscussion() }
                    .disabled(trimmedSubject.isEmpty)
                    .help("Start a discussion about this subject without writing to a seat")
                    .focusable()
                    .focused($focus, equals: .discuss)
                Spacer()
            }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: Theme.chatMaxWidth, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .inboxKeyboard($focus, focused: focused,
                       order: InboxTabOrder.write(canSend: hasMessage && !model.inbox.busy, canDiscuss: !trimmedSubject.isEmpty),
                       press: press, step: step)
        // The form opens with the keyboard in To, and ⌘N puts it back there while the form is shown.
        .onAppear { focus = .to }
        .onChange(of: model.inbox.newMessageRequests) { focus = .to }
    }

    private var trimmedSubject: String { subject.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var hasMessage: Bool {
        !seat.isEmpty && !trimmedSubject.isEmpty && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var seatChoices: [String] { [""] + model.inbox.list.seats.map(\.name) }

    private func startDiscussion() {
        discuss(.subject(trimmedSubject, seat: seat.isEmpty ? nil : seat))
    }

    /// Space on a focused control: presses a button, or moves a pop-up to its next choice.
    private func press(_ target: InboxFocus) -> Bool {
        switch target {
        case .to: seat = cycledChoice(seatChoices, from: seat, by: 1)
        case .delivery: model.inbox.delivery = cycledChoice(InboxDelivery.allCases, from: model.inbox.delivery, by: 1)
        case .send: if hasMessage && !model.inbox.busy { send() } else { return false }
        case .discuss: if trimmedSubject.isEmpty { return false } else { startDiscussion() }
        case .subject, .text, .done, .option, .messages: return false
        }
        return true
    }

    /// The arrow keys on a focused pop-up move its choice.
    private func step(_ target: InboxFocus, by offset: Int) -> Bool {
        switch target {
        case .to: seat = cycledChoice(seatChoices, from: seat, by: offset)
        case .delivery: model.inbox.delivery = cycledChoice(InboxDelivery.allCases, from: model.inbox.delivery, by: offset)
        default: return false
        }
        return true
    }

    private func send() {
        guard let client = model.inboxClient() else { return }
        let (to, about, body) = (seat, subject.trimmingCharacters(in: .whitespacesAndNewlines), text)
        Task {
            if await model.inbox.write(seat: to, subject: about, text: body, client: client) {
                seat = ""; subject = ""; text = ""
            }
        }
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
