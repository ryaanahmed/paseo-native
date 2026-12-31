#if os(iOS)
import PaseoKit
import SwiftUI

struct MobileInboxView: View {
    @Environment(AppModel.self) private var model

    // The page sits in the split view's detail column, which has no navigation stack of its own on a phone, so a
    // pushed destination never appears there. The open conversation replaces the index instead.
    var body: some View {
        if case .conversation(let id) = model.inbox.selection {
            MobileInboxConversationView(id: id, model: model)
                .id(id)
                .navigationBarBackButtonHidden(true)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(model.destination == .seats ? "Karkhana" : "Inbox", systemImage: "chevron.left") { model.inbox.showIndex() }
                            .disabled(model.inbox.busy)
                    }
                }
        } else {
            MobileInboxIndex(index: model.inboxGroups.index).equatable()
        }
    }

    static func openConversation(_ model: AppModel, id: String) async {
        guard !model.inbox.busy else { return }
        await model.inbox.select(id, client: model.inboxClient())
    }
}

private struct MobileInboxIndex: View, Equatable {
    let index: InboxIndex
    @Environment(AppModel.self) private var model
    @State private var writing = false
    @FocusState private var filterFocused: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.index == rhs.index }

    var body: some View {
        @Bindable var inbox = model.inbox
        return List {
            InboxProjectPicker(inbox: inbox).equatable()
            InboxSortPicker(inbox: inbox).equatable()
            TextField("Search Inbox and Archive", text: $inbox.filter)
                .focused($filterFocused)
                .submitLabel(.search)
                .onSubmit { filterFocused = false }
                .onKeyPress(.escape) {
                    inbox.filter = ""
                    filterFocused = false
                    return .handled
                }
            if inbox.showDone {
                Picker("Archive", selection: $inbox.archiveFilter) {
                    Text("All").tag(InboxArchiveFilter.all)
                    Text("No response").tag(InboxArchiveFilter.noResponse)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(!inbox.filter.isEmpty)
            }
            if inbox.wantsHistory {
                if let note = inbox.historyNote { Text(note).font(.footnote).foregroundStyle(.secondary) }
                groups(index.waitingGroups, of: index.waiting)
            } else if !index.waiting.isEmpty {
                Section("Waiting on you") {
                    groups(index.waitingGroups, of: index.waiting)
                }
            }
            if !index.withCoFounder.isEmpty {
                Section("With John") {
                    groups(index.withCoFounderGroups, of: index.withCoFounder, dimmed: true)
                }
            }
            if index.isEmpty {
                Text(inboxEmptyText(filtered: !inbox.filter.isEmpty, done: inbox.showDone, archiveFilter: inbox.archiveFilter,
                                    project: inbox.projects.entry(inbox.project)?.name))
                    .foregroundStyle(.secondary)
            }
            if let error = inbox.lastError { Text(error).foregroundStyle(Theme.destructive) }
        }
        .refreshable { await model.pollInbox(force: true) }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle(inbox.showDone ? "Archive" : "Inbox")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    model.showInboxList(archive: !inbox.showDone)
                } label: {
                    Label(inbox.showDone ? "Inbox" : "Archive", systemImage: inbox.showDone ? "tray" : "archivebox")
                }
                Button {
                    writing = true
                } label: {
                    Label("Write", systemImage: "square.and.pencil")
                }
                .disabled(inbox.busy)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dismissInboxFilter)) { notification in
            if notification.object as? AppModel === model { filterFocused = false }
        }
        .sheet(isPresented: $writing) { MobileInboxWriteView() }
        .task { await model.followInboxGroups() }
    }

    /// A section's rows under their headings: Project sort's project titles, or none in the other orders. A heading
    /// is a row of its own that opens nothing.
    private func groups(_ groups: [InboxIndexGroup], of section: [InboxIndexRow], dimmed: Bool = false) -> some View {
        ForEach(groups) { group in
            switch group.heading {
            case .untitled: EmptyView()
            case .project(let title): heading(Text(verbatim: title))
            case .other: heading(Text("Other"))
            }
            rows(section[group.rows], dimmed: dimmed)
        }
    }

    private func heading(_ text: Text) -> some View {
        text.font(.footnote.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
            .accessibilityAddTraits(.isHeader)
            .listRowSeparator(.hidden, edges: .bottom)
    }

    private func rows(_ rows: ArraySlice<InboxIndexRow>, dimmed: Bool = false) -> some View {
        ForEach(rows) { row in
            Button {
                if let id = row.conversationId {
                    Task { await MobileInboxView.openConversation(model, id: id) }
                } else {
                    model.openInboxRow(row)
                }
            } label: {
                HStack(alignment: .top, spacing: 6) {
                    InboxMarks(waitingOnYou: row.waitingOnYou, card: row.card)
                    InboxIndexRowContent(row: row)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .foregroundStyle(Theme.foreground)
                .opacity(dimmed ? 0.55 : 1)
            }
            .buttonStyle(.plain)
            .disabled(model.inbox.busy)
        }
    }
}

struct MobileInboxConversationView: View {
    let id: String
    @Environment(AppModel.self) private var model
    @State private var links: InboxLinks

    init(id: String, model: AppModel) {
        self.id = id
        _links = State(initialValue: InboxLinks(model: model))
    }

    var body: some View {
        #if DEBUG
        let _ = InboxBuildProbe.count(\.reader, in: model.inbox)
        #endif
        Group {
            if let conversation = model.inbox.open, conversation.id == id {
                VStack(spacing: 0) {
                    header(conversation)
                    MobileInboxHistory(thread: id, marker: conversation.unreadMessageId, messages: conversation.messages)
                    MobileInboxComposer(conversation: conversation)
                }
                .navigationTitle(conversation.subject)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        if !model.inbox.openIsClosed {
                            Button("Archive", systemImage: "archivebox") { model.archiveInboxConversation() }
                                .disabled(!model.inbox.canActOnConversation)
                        }
                    }
                }
            } else if let error = model.inbox.lastError {
                ContentUnavailableView {
                    Label("Couldn’t load conversation", systemImage: "exclamationmark.bubble")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await MobileInboxView.openConversation(model, id: id) } }
                }
            } else {
                ProgressView()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.openURL, links.action)
    }

    private func header(_ conversation: InboxConversation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(conversation.seat)
                if let progress = model.inbox.openProgress {
                    Text(verbatim: "·")
                    Text(verbatim: progress).layoutPriority(1)
                } else if model.inbox.openIsClosed {
                    Text(verbatim: "·")
                    Text("closed")
                }
            }
            if conversation.isForCoFounderOnly && !model.inbox.openIsClosed {
                Text("Asked of John. You can answer it too.")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    static func sendReply(_ model: AppModel, id: String) async -> Bool {
        guard model.inbox.canActOnConversation, model.inbox.open?.id == id,
              !model.inbox.drafts.reply(id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let client = model.inboxClient() else { return false }
        return await model.inbox.reply(.archiving, client: client, reactivate: model.reactivateInbox)
    }
}

private struct MobileInboxComposer: View {
    let conversation: InboxConversation
    @Environment(AppModel.self) private var model
    @FocusState private var replying: Bool
    private var id: String { conversation.id }

    var body: some View {
        #if DEBUG
        let _ = InboxBuildProbe.count(\.composer, in: model.inbox)
        #endif
        let unavailable = conversation.replyRoute?.kind == .unavailable
        let canAnswer = !unavailable && model.inbox.openQuestion != nil
        return VStack(alignment: .leading, spacing: 6) {
            Divider()
            InboxReplyNotice(route: conversation.replyRoute)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            if let error = model.inbox.detailFailure {
                HStack {
                    Text(error).font(.footnote).foregroundStyle(Theme.destructive)
                    Button("Try Again") { Task { await MobileInboxView.openConversation(model, id: id) } }
                }
            } else if let error = model.inbox.replyFailure ?? model.inbox.lastError {
                Text(error).font(.footnote).foregroundStyle(Theme.destructive)
            }
            HStack(alignment: .bottom) {
                TextField(canAnswer ? "Reply or answer detail" : "Reply", text: replyText, axis: .vertical)
                    .lineLimit(2...5)
                    .textFieldStyle(.roundedBorder)
                    .focused($replying)
                // A send moves the conversation to Archive and returns to the list.
                Button("Send") {
                    guard model.inbox.canActOnConversation else { return }
                    Task {
                        if await MobileInboxConversationView.sendReply(model, id: id), model.inbox.selection == nil { replying = false }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(unavailable || !model.inbox.canActOnConversation || !model.inbox.drafts.conversationsWithDrafts.contains(id))
            }
            .disabled(model.inbox.busy)
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private var replyText: Binding<String> {
        Binding(get: { model.inbox.drafts.reply(id) }, set: { model.inbox.drafts.setReply($0, for: id) })
    }
}

/// The reader starts with the latest page. Paging keeps any bottom scroll within a bounded number of messages.
private struct MobileInboxHistory: View {
    private static let pageSize = 48
    let thread: String
    let marker: String?
    let messages: [InboxMessage]
    @Environment(AppModel.self) private var model
    @Environment(\.self) private var environment
    @State private var cache = TimelineRenderCache(limit: 144)
    @State private var earlierEnd: Int?
    @State private var preparedIDs: Set<String> = []
    @State private var shownPage: Page?

    private struct Page: Equatable {
        let end: Int?
        let lastID: String?
        let count: Int
        let send: Int
    }

    var body: some View {
        let send = model.inbox.sends
        let end = shownPage.map { $0.send != send } == true ? nil : earlierEnd
        let upper = min(end ?? messages.count, messages.count)
        let lower = max(0, upper - Self.pageSize)
        let window = messages[lower..<upper]
        let page = Page(end: end, lastID: window.last?.id, count: window.count, send: send)

        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if lower > 0 {
                        Button("Earlier Messages") { earlierEnd = lower }
                    }
                    ForEach(window) { message in
                        MobileInboxMessageView(message: message, prepared: preparedIDs.contains(message.id))
                            .background {
                                if marker == message.id {
                                    InboxReadReceipt(thread: thread, message: message.id)
                                }
                            }
                            .environment(\.timelineRenderRow,
                                         TimelineRenderRow(cache: cache, key: .init(rowID: message.id, slot: 0), revision: 0))
                    }
                    if end != nil {
                        Button("Newer Messages") {
                            let next = upper + Self.pageSize
                            earlierEnd = next >= messages.count ? nil : next
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding()
            }
            .id(end)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .scrollDismissesKeyboard(.interactively)
            .task(id: page) {
                await prepare(window)
                guard !Task.isCancelled else { return }
                let sent = shownPage.map { $0.send != send } == true
                let changedPage = shownPage == nil || shownPage?.end != end
                shownPage = page
                if sent { earlierEnd = nil }
                if sent || changedPage {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
    }

    private func prepare(_ window: ArraySlice<InboxMessage>) async {
        let pending: [TimelineRenderCache.Pending] = window.compactMap { message in
            let key = TimelineRenderCache.Key(rowID: message.id, slot: 0)
            guard !message.text.isEmpty else { return nil }
            if cache.holds(key, revision: 0) {
                _ = cache.entry(key, revision: 0)
                return nil
            }
            return .init(key: key, revision: 0, text: message.text, reply: true)
        }
        if !pending.isEmpty {
            let palette = ReplyPalette.current(for: environment)
            let work = Task.detached(priority: .userInitiated) {
                TimelineRenderPreparation.prepare(pending, palette: palette, width: nil)
            }
            let prepared = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            cache.install(prepared)
        }
        preparedIDs = Set(window.map(\.id))
    }
}

struct MobileInboxMessageView: View {
    let message: InboxMessage
    let prepared: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        let inbox = model.inbox
        let open = message.id == inbox.openQuestion?.id
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(message.isFromOwner ? String(localized: "You", bundle: AppBuild.resources) : message.from)
                    .fontWeight(.semibold)
                if let at = message.at { InboxTime(date: at).foregroundStyle(.secondary) }
            }
            .font(.caption)
            if !message.text.isEmpty {
                if prepared {
                    MarkdownView(text: message.text, renderMedia: false, continuousSelection: true)
                } else {
                    Text(inbox.openText[message.id] ?? AttributedString(message.text))
                }
            }
            if let number = message.answer {
                Text(inbox.openAnswers[message.id].map {
                    String(localized: "Answered \(number): \($0.text)", bundle: AppBuild.resources)
                } ?? String(localized: "Answered \(number)", bundle: AppBuild.resources))
                    .font(.footnote)
                    .foregroundStyle(Theme.accent)
            }
            if !message.options.isEmpty && !message.files.isEmpty {
                Text("Evidence for the whole card").font(.subheadline.weight(.semibold))
            }
            ForEach(message.files, id: \.self) { path in
                Button { model.openInboxFile(path) } label: {
                    Label(path, systemImage: "doc").lineLimit(1).truncationMode(.middle)
                }
            }
            if let recommendation = message.recommendation, !recommendation.isEmpty {
                Text("\(message.from) recommends: \(recommendation)").font(.footnote)
            }
            ForEach(message.options, id: \.n) { option in
                if open {
                    Button {
                        guard inbox.canActOnConversation else { return }
                        Task { await Self.answer(model, message: message, option: option.n) }
                    } label: {
                        optionLabel(option)
                            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .disabled(!inbox.canActOnConversation || inbox.open?.replyRoute?.kind == .unavailable)
                } else {
                    optionLabel(option)
                }
                InboxOptionDetails(option: option).padding(.leading, 12)
            }
            if let receipt = message.receipt { InboxReceiptMark(receipt: receipt) }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(message.isFromOwner ? Theme.surface2 : Theme.surface1, in: RoundedRectangle(cornerRadius: 12))
    }

    private func optionLabel(_ option: InboxOption) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(option.n). \(option.text)").multilineTextAlignment(.leading)
            if Self.isRecommended(option, in: message) {
                Label("Recommended", systemImage: "star.fill").font(.caption)
            }
        }
    }

    static func answer(_ model: AppModel, message: InboxMessage, option: Int) async {
        guard model.inbox.canActOnConversation, model.inbox.openQuestion == message,
              let client = model.inboxClient() else { return }
        _ = await model.inbox.answer(option, client: client, reactivate: model.reactivateInbox)
    }

    /// The plugin carries a free-text recommendation. Mark the option when it gives a number or exact option text.
    static func isRecommended(_ option: InboxOption, in message: InboxMessage) -> Bool {
        guard let recommendation = message.recommendation?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        let number = recommendation.prefix(while: \.isNumber)
        return Int(number) == option.n || recommendation.caseInsensitiveCompare(option.text) == .orderedSame
    }
}

struct MobileInboxWriteView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Picker("To", selection: field(\.seat)) {
                    inboxSeatChoices(model.inbox.recipients)
                }
                TextField("Subject", text: field(\.subject))
                TextField("Message", text: field(\.text), axis: .vertical).lineLimit(4...10)
                if let error = model.inbox.lastError { Text(error).foregroundStyle(Theme.destructive) }
            }
            .disabled(model.inbox.busy)
            .navigationTitle("New message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(model.inbox.busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { send() }
                        .disabled(model.inbox.busy || !model.inbox.canWrite)
                }
            }
        }
        .interactiveDismissDisabled(model.inbox.busy)
    }

    private func field(_ key: WritableKeyPath<InboxNewMessageDraft, String>) -> Binding<String> {
        let drafts = model.inbox.drafts
        return Binding(get: {
            key == \InboxNewMessageDraft.seat ? model.inbox.selectedRecipient : drafts.newMessage[keyPath: key]
        }, set: { value in
            var changed = drafts.newMessage
            changed[keyPath: key] = value
            drafts.setNewMessage(changed)
        })
    }

    private func send() {
        guard !model.inbox.busy, let client = model.inboxClient() else { return }
        Task {
            let sends = model.inbox.sends
            guard await model.inbox.write(.archiving, client: client),
                  model.inbox.sends != sends, model.inbox.selection == nil else { return }
            if model.destination != .seats { model.inbox.showDone = false }
            dismiss()
        }
    }
}
#endif
