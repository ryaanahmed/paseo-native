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

    /// The file panel's width, while the inbox is shown.
    @State private var panelWidth: Double = 520

    var body: some View {
        HStack(spacing: 0) {
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The panel beside the conversation, which stays where it is: the Files and Docs trees, and the files
            // opened from them or from a link in a message.
            if model.inbox.files.isOpen {
                PaneResizeHandle(width: $panelWidth, range: 320...960, column: .trailing) {}
                InboxFilePanel(files: model.inbox.files)
                    .frame(width: panelWidth)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.surface0)
        .environment(\.openURL, links.action)
        .task { await model.followInboxGroups() }
    }

    /// The index, or what it opened in its place.
    @ViewBuilder private var page: some View {
        switch model.inbox.selection {
        case nil:
            InboxIndexView(index: model.inboxGroups.index).equatable()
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
                    if let error = model.inbox.lastError {
                        Text(error).foregroundStyle(Theme.destructive)
                        Button("Try Again") { model.openInboxConversation(id, order: model.keyboard.readerOrder) }
                    } else {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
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
                Label(model.destination == .seats ? "Karkhana" : (model.inbox.showDone ? "Archive" : "Inbox"), systemImage: "chevron.left").font(.ui(size: 13))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accentBright)
            .help("Back to the list (u)")
            Spacer()
            InboxFilePanelButton()
        }
        .frame(height: 34)
        .modifier(InboxColumn())
    }
}

// MARK: File panel

/// The inbox's control that opens or closes the file panel, as f does.
private struct InboxFilePanelButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let open = model.inbox.files.isOpen
        Button { model.toggleInboxFilePanel() } label: {
            Label("Files", systemImage: "sidebar.right").font(.ui(size: 13))
                .foregroundStyle(open ? Theme.accentBright : Color.primary)
        }
        .buttonStyle(.plain)
        .help(open ? "Hide the Files and Docs panel (f)" : "Show the Files and Docs panel (f)")
        .accessibilityAddTraits(open ? .isSelected : [])
    }
}

/// The panel's strip: the fixed Files and Docs tabs, then a tab per opened file, over the tree or the file view a
/// workspace's file tab shows.
private struct InboxFilePanel: View {
    let files: InboxFiles
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    InboxTreeTabChip(tree: .files, selected: files.front == .tree(.files))
                    InboxTreeTabChip(tree: .docs, selected: files.front == .tree(.docs))
                    if !files.tabs.isEmpty {
                        Rectangle().fill(Theme.border).frame(width: 1, height: 16).padding(.horizontal, 4)
                    }
                    ForEach(files.tabs) { tab in
                        InboxFileTabChip(tab: tab, selected: tab == files.selected, files: files)
                    }
                }
                .padding(.horizontal, 8)
            }
            .frame(height: 34)
            PaneDivider(.horizontal)
            switch files.front {
            case .tree(let tree):
                FileTreeList(tree: files.tree(tree),
                             noDirectory: String(localized: "No seat's directory is known yet", bundle: AppBuild.resources),
                             open: { model.openInboxTreeFile($0, from: tree) },
                             refresh: { model.refreshInboxTree(tree) })
                    .id(tree)
            case .file(let tab):
                if let host = model.host(tab.serverId) {
                    let line = files.lines[tab]
                    FileViewer(host: host, cwd: (tab.path as NSString).deletingLastPathComponent,
                               path: (tab.path as NSString).lastPathComponent, line: line)
                        // A link opened again reads the file again and returns to its line.
                        .id(tab.id + ":" + String(line ?? 0) + ":" + String(files.opens))
                } else {
                    Spacer()
                }
            }
        }
        .frame(maxHeight: .infinity)
        .background(Theme.surface0)
    }
}

/// Files or Docs: a fixed tab, which has no close button.
private struct InboxTreeTabChip: View {
    let tree: InboxFiles.Tree
    let selected: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        Button { model.showInboxTree(tree) } label: {
            Label(tree == .files ? "Files" : "Docs", systemImage: tree == .files ? "folder" : "books.vertical")
                .font(.ui(size: 12, weight: selected ? .medium : .regular)).lineLimit(1)
        }
        .buttonStyle(.plain)
        .help(tree == .files ? "The seats' directory" : "Each checkout's docs directory")
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(selected ? Theme.surface2 : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct InboxFileTabChip: View {
    let tab: InboxFiles.Tab
    let selected: Bool
    let files: InboxFiles

    var body: some View {
        HStack(spacing: 4) {
            Button { files.select(tab) } label: {
                Label { Text(verbatim: tab.name) } icon: { Image(systemName: "doc.text") }
                    .font(.ui(size: 12)).lineLimit(1)
            }
            .buttonStyle(.plain)
            .help(tab.path)
            Button { files.close(tab) } label: {
                Image(systemName: "xmark").font(.ui(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.muted)
            .help("关闭标签")
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(selected ? Theme.surface2 : Color.clear, in: RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: Index

/// A date change only redraws this line, never the rows below it.
private struct InboxHistoryNote: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let note = model.inbox.historyNote {
            Text(note).font(.ui(size: 12)).foregroundStyle(Theme.muted)
                .padding(.bottom, 6).modifier(InboxColumn())
        }
    }
}

/// The inbox shows what waits on the owner, then the dimmed co-founder section. Archive shows the closed
/// conversations and those waiting on a seat, all of them or only mail without a response.
private struct InboxIndexView: View, Equatable {
    let index: InboxIndex
    @Environment(AppModel.self) private var model
    /// The order the list last scrolled the highlight into view in. Only the reveal task reads and writes it.
    @State private var revealedSort: InboxSort?

    // A seat changing status can publish new groups without changing either section of the index.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.index == rhs.index }

    var body: some View {
        #if DEBUG
        let _ = InboxBuildProbe.count(\.index, in: model.inbox)
        #endif
        let done = model.inbox.showDone
        VStack(spacing: 0) {
            InboxIndexHeader()
            if model.inbox.wantsHistory { InboxHistoryNote() }
            PaneDivider(.horizontal)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let earlier = model.inbox.pageTarget(index, older: false) {
                            Button(inboxPageTitle(later: false, sort: index.sort)) { goToPage(earlier) }.modifier(InboxColumn())
                        }
                        // The page's rows under their headings; only Project sort has headings. A heading is not a
                        // row: the page holds the same rows, and j and k pass over the headings.
                        ForEach(model.inbox.visibleGroups(index)) { group in
                            InboxGroupHeading(heading: group.heading, withCoFounder: false)
                            ForEach(index.waiting[group.rows]) { row in
                                InboxIndexRowView(row: row, dimmed: false)
                            }
                        }
                        if let later = model.inbox.pageTarget(index, older: true) {
                            Button(inboxPageTitle(later: true, sort: index.sort)) { goToPage(later) }.modifier(InboxColumn())
                        }
                        if !index.withCoFounder.isEmpty {
                            if !index.waiting.isEmpty {
                                Rectangle().fill(Theme.borderAccent.opacity(0.5)).frame(height: 1)
                                    .padding(.vertical, 6)
                            }
                            Text("With John").font(.ui(size: 12)).foregroundStyle(Theme.muted)
                                .padding(.vertical, 6)
                                .modifier(InboxColumn(probe: .coFounderSectionTitle))
                            ForEach(index.withCoFounderGroups) { group in
                                InboxGroupHeading(heading: group.heading, withCoFounder: true)
                                ForEach(index.withCoFounder[group.rows]) { row in
                                    InboxIndexRowView(row: row, dimmed: true)
                                }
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
                // A new highlight, or a new order arriving with the highlight unchanged, brings the highlighted row
                // into view once.
                .task(id: InboxReveal(row: model.keyboard.highlighted(.inbox, page: model.navMainPage), sort: index.sort)) {
                    guard let id = model.keyboard.highlighted(.inbox, page: model.navMainPage) else { return }
                    // A new order replaces the rows even when it arrives with its page already turned: the
                    // derivation turns the page before it publishes the index, so `revealRow` then finds nothing to
                    // do. Either way give the new rows one pass to mount before addressing one of them.
                    let turned = model.inbox.revealRow(id, in: model.inboxGroups.index)
                    if turned || revealedSort != index.sort {
                        do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                    }
                    guard !Task.isCancelled else { return }
                    revealedSort = index.sort
                    proxy.scrollTo(KeyboardNavigation.scrollID(.inbox, id))
                }
            }
            if let error = model.inbox.lastError {
                Text(error).font(.ui(size: 11)).foregroundStyle(Theme.destructive).lineLimit(2)
                    .padding(.vertical, 10)
                    .modifier(InboxColumn())
            }
        }
    }

    private func goToPage(_ id: String) {
        model.keyboard.pane = .main
        model.keyboard.inboxRow = id
    }

    private func emptyText(done: Bool) -> String {
        inboxEmptyText(filtered: !model.inbox.filter.isEmpty, done: done, archiveFilter: model.inbox.archiveFilter,
                       project: model.inbox.projects.entry(model.inbox.project)?.name)
    }
}

/// What the index view scrolls to the highlight for: the highlight itself, and the order it is shown in.
private struct InboxReveal: Equatable {
    let row: String?
    let sort: InboxSort
}

/// A project's title above its rows in Project sort, or "Other" above the rows of no known project. Draws nothing for
/// an index that is not grouped.
private struct InboxGroupHeading: View {
    let heading: InboxIndexGroup.Heading
    /// Under "With John": the frame probe keeps its headings apart from the same project's above.
    let withCoFounder: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        #if DEBUG
        let _ = InboxBuildProbe.count(\.headings, in: model.inbox)
        #endif
        switch heading {
        case .untitled:
            EmptyView()
        case .project(let title):
            label(Text(verbatim: title), probe: .groupHeading(title, withCoFounder: withCoFounder))
        case .other:
            label(Text("Other"), probe: .groupHeading(nil, withCoFounder: withCoFounder))
        }
    }

    private func label(_ text: Text, probe: InboxColumnProbe.Target) -> some View {
        text.font(.ui(size: 12, weight: .semibold)).foregroundStyle(Theme.muted).lineLimit(1)
            .padding(.top, 10).padding(.bottom, 2).padding(.leading, 8)
            .accessibilityAddTraits(.isHeader)
            .modifier(InboxColumn(probe: probe))
    }
}

/// The header's three parts: the lists with the project menu, the sort menu, and the actions. One row when all fit.
/// Otherwise the lists start the first row and the actions the last, and the sort menu goes beside the lists when they
/// fit there, else before the actions. When neither has room it gives up its text a step at a time (the sort menu is
/// a `ViewThatFits` whose narrowest form is an icon, still named Sort for VoiceOver), and only then takes a row of its
/// own, so no width makes a control spill out of the column. Every arrangement uses the same three controls, so
/// resizing keeps the menus and the focused search field alive. The actions are measured at their ideal width for one
/// row and at their narrowest for a shared row.
private struct InboxHeaderLayout: Layout {
    let listWidth: CGFloat
    /// The project menu's narrowest and widest: the lists' fixed width holds it at its widest.
    static let projectMenuWidth: ClosedRange<CGFloat> = 90...160
    private static let gap: CGFloat = 12
    private static let rowGap: CGFloat = 8

    private struct Part {
        var origin: CGPoint
        var proposal: ProposedViewSize
        var size: CGSize
    }

    private struct Arrangement {
        var lists: Part
        var sort: Part
        var actions: Part
        var size: CGSize
    }

    private func arrange(_ width: CGFloat?, _ views: Subviews) -> Arrangement {
        let gap = Self.gap
        // The sort menu's forms, widest first: all it shows given all it asks for, what it shows given a point less
        // (its value without its label), and its icon, which it shows given nothing.
        let sortFull = views[1].sizeThatFits(.unspecified)
        var sortForms = [sortFull]
        for proposal in [sortFull.width - 1, 0] {
            let form = views[1].sizeThatFits(ProposedViewSize(width: max(proposal, 0), height: nil))
            if form.width < sortForms[sortForms.count - 1].width { sortForms.append(form) }
        }
        let ideal = views[2].sizeThatFits(.unspecified)
        let oneRow = listWidth + gap + sortFull.width + gap + ideal.width
        let available = width.flatMap { $0.isFinite ? $0 : nil } ?? oneRow

        // One row: the lists keep their fixed width, so switching lists or projects moves nothing after them.
        if available >= oneRow {
            let listsProposal = ProposedViewSize(width: listWidth, height: nil)
            let lists = views[0].sizeThatFits(listsProposal)
            let actionsStart = listWidth + gap + sortFull.width + gap
            let actionsProposal = ProposedViewSize(width: available - actionsStart, height: nil)
            let actions = views[2].sizeThatFits(actionsProposal)
            let height = max(lists.height, sortFull.height, actions.height)
            return Arrangement(
                lists: Part(origin: CGPoint(x: (listWidth - lists.width) / 2, y: (height - lists.height) / 2),
                            proposal: listsProposal, size: lists),
                sort: Part(origin: CGPoint(x: listWidth + gap, y: (height - sortFull.height) / 2),
                           proposal: .unspecified, size: sortFull),
                actions: Part(origin: CGPoint(x: actionsStart, y: (height - actions.height) / 2),
                              proposal: actionsProposal, size: actions),
                size: CGSize(width: actionsStart + actions.width, height: height))
        }

        // Two rows. Each form of the sort menu, widest first, tries beside the lists and then before the actions,
        // so the menu gives up its text before it gives up a place on a shared row.
        let row = ProposedViewSize(width: available, height: nil)
        // The lists fit beside it when they fit with the project menu narrowed as far as it goes. Measuring the lists
        // would not tell: their labels truncate to fit any width.
        let narrowestLists = listWidth - (Self.projectMenuWidth.upperBound - Self.projectMenuWidth.lowerBound)
        let narrowestActions = views[2].sizeThatFits(ProposedViewSize(width: 0, height: nil)).width
        let lists = views[0].sizeThatFits(row)
        let top = lists.height + Self.rowGap
        for form in sortForms {
            let sortProposal = ProposedViewSize(width: form.width, height: nil)
            if available - gap - form.width >= narrowestLists {
                let besideProposal = ProposedViewSize(width: available - gap - form.width, height: nil)
                let beside = views[0].sizeThatFits(besideProposal)
                let first = max(beside.height, form.height)
                let actions = views[2].sizeThatFits(row)
                return Arrangement(
                    lists: Part(origin: CGPoint(x: 0, y: (first - beside.height) / 2), proposal: besideProposal,
                                size: beside),
                    sort: Part(origin: CGPoint(x: beside.width + gap, y: (first - form.height) / 2),
                               proposal: sortProposal, size: form),
                    actions: Part(origin: CGPoint(x: 0, y: first + Self.rowGap), proposal: row, size: actions),
                    size: CGSize(width: max(beside.width + gap + form.width, actions.width),
                                 height: first + Self.rowGap + actions.height))
            }
            if available - gap - form.width >= narrowestActions {
                let actionsProposal = ProposedViewSize(width: available - gap - form.width, height: nil)
                let actions = views[2].sizeThatFits(actionsProposal)
                let second = max(form.height, actions.height)
                return Arrangement(
                    lists: Part(origin: .zero, proposal: row, size: lists),
                    sort: Part(origin: CGPoint(x: 0, y: top + (second - form.height) / 2), proposal: sortProposal,
                               size: form),
                    actions: Part(origin: CGPoint(x: form.width + gap, y: top + (second - actions.height) / 2),
                                  proposal: actionsProposal, size: actions),
                    size: CGSize(width: max(lists.width, form.width + gap + actions.width), height: top + second))
            }
        }

        // Three rows: the sort menu alone between the lists and the actions, in the widest form the column holds.
        let form = sortForms.first { $0.width <= available } ?? sortForms[sortForms.count - 1]
        let actionsTop = top + form.height + Self.rowGap
        let actions = views[2].sizeThatFits(row)
        return Arrangement(
            lists: Part(origin: .zero, proposal: row, size: lists),
            sort: Part(origin: CGPoint(x: 0, y: top), proposal: ProposedViewSize(width: form.width, height: nil),
                       size: form),
            actions: Part(origin: CGPoint(x: 0, y: actionsTop), proposal: row, size: actions),
            size: CGSize(width: max(lists.width, form.width, actions.width), height: actionsTop + actions.height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(proposal.width, subviews)
        for (view, part) in zip(subviews, [arrangement.lists, arrangement.sort, arrangement.actions]) {
            view.place(at: CGPoint(x: bounds.minX + part.origin.x, y: bounds.minY + part.origin.y), anchor: .topLeading,
                       proposal: part.proposal)
        }
    }
}

private struct InboxIndexHeader: View {
    @Environment(AppModel.self) private var model
    @FocusState private var filterFocused: Bool

    var body: some View {
        #if DEBUG
        let _ = InboxBuildProbe.count(\.headers, in: model.inbox)
        #endif
        let done = model.inbox.showDone
        InboxHeaderLayout(listWidth: done ? 470 : 342) {
            lists(done: done)
            // Not fixed in size: the layout offers it the width of the form that fits.
            InboxSortPicker(inbox: model.inbox)
                .equatable()
                .modifier(InboxColumnProbe(target: .sort))
            actions
        }
        .padding(.vertical, 10)
        .modifier(InboxColumn())
        .onReceive(NotificationCenter.default.publisher(for: .focusInboxFilter)) { _ in filterFocused = true }
        .onReceive(NotificationCenter.default.publisher(for: .dismissInboxFilter)) { notification in
            if notification.object as? AppModel === model { filterFocused = false }
        }
    }

    private func lists(done: Bool) -> some View {
        #if DEBUG
        InboxBuildProbe.count(\.lists, in: model.inbox)
        #endif
        @Bindable var inbox = model.inbox
        return HStack(spacing: 12) {
            listButton(showsDone: false, selected: !done)
            listButton(showsDone: true, selected: done)
            InboxProjectPicker(inbox: inbox)
                .equatable()
                .labelsHidden()
                .frame(minWidth: InboxHeaderLayout.projectMenuWidth.lowerBound,
                       maxWidth: InboxHeaderLayout.projectMenuWidth.upperBound)
                .modifier(InboxColumnProbe(target: .project))
            if done {
                Picker("Archive", selection: $inbox.archiveFilter) {
                    Text("All").tag(InboxArchiveFilter.all)
                    Text("No response").tag(InboxArchiveFilter.noResponse)
                }
                .pickerStyle(.menu).labelsHidden().frame(width: 116)
                .disabled(!inbox.filter.isEmpty)
                .help("No response: mail you wrote last that no seat has answered")
            }
        }
    }

    private var actions: some View {
        #if DEBUG
        InboxBuildProbe.count(\.actions, in: model.inbox)
        #endif
        @Bindable var inbox = model.inbox
        return HStack(spacing: 12) {
            TextField("Filter (/)", text: $inbox.filter)
                .textFieldStyle(.roundedBorder).font(.ui(size: 13))
                .frame(minWidth: 110, maxWidth: 260)
                .modifier(InboxColumnProbe(target: .search))
                .focused($filterFocused)
                // Return keeps the filter and gives the keys to the rows; Esc clears it.
                .onSubmit { leaveFilter(clearing: false) }
                .onExitCommand {
                    if filterFocused { leaveFilter(clearing: true) }
                }
            Spacer()
            InboxFilePanelButton()
            Button { model.inbox.newMessage() } label: {
                Label("Write", systemImage: "square.and.pencil").font(.ui(size: 13))
            }
            .buttonStyle(.plain)
            .help("Write to a seat")
            .fixedSize()
            .modifier(InboxColumnProbe(target: .write))
        }
    }

    @ViewBuilder private func listButton(showsDone: Bool, selected: Bool) -> some View {
        let button = Button {
            model.showInboxList(archive: showsDone)
        } label: {
            Label(showsDone ? "Archive" : "Inbox", systemImage: showsDone ? "archivebox" : "tray")
                .font(.ui(size: 16, weight: selected ? .medium : .regular))
                .foregroundStyle(selected ? Color.primary : Theme.muted)
        }
        .help(showsDone ? "Closed conversations (a, or d to switch)" : "Open conversations (i, or d to switch)")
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
    @Environment(AppModel.self) private var model

    var body: some View {
        #if DEBUG
        let _ = InboxBuildProbe.count(\.rows, in: model.inbox)
        #endif
        HStack(alignment: .top, spacing: 6) {
            Button { model.openInboxRow(row) } label: {
                HStack(alignment: .top, spacing: 4) {
                    InboxMarks(waitingOnYou: row.waitingOnYou, card: row.card).padding(.top, 2)
                    InboxIndexRowContent(row: row)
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
    /// The appearance the messages are drawn in: their fonts and colours.
    @Environment(\.self) private var environment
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
        #if DEBUG
        let _ = InboxBuildProbe.count(\.reader, in: model.inbox)
        #endif
        let question = model.inbox.openQuestion
        let palette = ReplyPalette.current(for: environment)
        // Read here so the view redraws when focus moves and its key handlers see where it is now.
        let focused = focus
        VStack(spacing: 0) {
            InboxBackBar()
            VStack(alignment: .leading, spacing: 3) {
                Text(conversation.subject).font(.ui(size: 17, weight: .medium)).lineLimit(2)
                HStack(spacing: 6) {
                    Text(conversation.seat)
                    if let status = model.inboxGroups.seatStatuses[conversation.id] { Text(verbatim: "·"); Text(seatStatusText(status)) }
                    if let progress = model.inbox.openProgress {
                        Text(verbatim: "·")
                        Text(verbatim: progress).layoutPriority(1)
                    } else if model.inbox.openIsClosed {
                        Text(verbatim: "·")
                        Text("closed")
                    }
                }
                .font(.ui(size: 12)).foregroundStyle(Theme.muted)
                if conversation.isForCoFounderOnly && !model.inbox.openIsClosed {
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
                            InboxMessageRows(messages: older, textSizes: textSizes, palette: palette).equatable()
                        }
                    }
                    InboxMessageRows(messages: newer, thread: conversation.id, marker: conversation.unreadMessageId, textSizes: textSizes, palette: palette).equatable()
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
            InboxReplyComposer(conversation: conversation, question: question, focus: $focus, reply: reply)
        }
        // A send of his, by key or button, shows his message: one scroll per send. A Command-Return send keeps the
        // reader and the keys in the reply box, which the store has emptied, for the next message. Any other send
        // ends text mode as Esc does, and the index then replaces the reader (`InboxModel.send`). The draft is
        // empty after a send, so nothing is lost. A failed send counts nothing and keeps the box focused.
        // An answer removes the option buttons, so a focused one goes without a focus change to report: the
        // control's hold on the keys is let go here, as Esc lets go of it.
        .onChange(of: model.inbox.sends) {
            scrollToNewest()
            if model.inbox.lastSendKind == .keeping {
                focus = .text
                return
            }
            focus = nil
            model.keyboard.controlHoldsKeys = false
            model.performNav(.leaveText)
        }
        .onAppear {
            model.keyboard.showReader(keyScrolls)
            // The conversation a Command-Return send from the new message form started opens ready for the next.
            if model.inbox.takeReplyFocus(conversation.id) { focus = .text }
        }
        .onDisappear { model.keyboard.hideReader(keyScrolls) }
        .inboxKeyboard($focus, focused: focused, order: { tabOrder(question: question) }, press: press, step: { _, _ in false })
        .inboxNavKeys($focus, focused: focused)
    }

    private var deliveryEnabled: Bool {
        conversation.replyRoute?.kind != .unavailable && model.inbox.canActOnConversation
    }

    private var canSend: Bool {
        deliveryEnabled && model.inbox.drafts.conversationsWithDrafts.contains(conversation.id)
    }

    private func tabOrder(question: InboxMessage?) -> [InboxFocus] {
        InboxTabOrder.conversation(options: question?.options.map(\.n) ?? [], canAnswer: deliveryEnabled, canSend: canSend,
                                   canClose: !model.inbox.openIsClosed && model.inbox.canActOnConversation)
    }

    /// Space on a focused control presses it.
    private func press(_ target: InboxFocus) -> Bool {
        switch target {
        case .option(let n): if deliveryEnabled { answer(n) } else { return false }
        case .send: if canSend { reply(.archiving) } else { return false }
        case .done:
            guard model.inbox.canActOnConversation, !model.inbox.openIsClosed else { return false }
            close()
        case .to, .subject, .text: return false
        }
        return true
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

    /// Sends the reply box. An archiving send moves the conversation to Archive and shows the index; a keeping
    /// send leaves it where it is, with the reader on it.
    private func reply(_ kind: InboxSendKind) {
        guard canSend, !inputMethodComposing() else { return }
        model.sendFromInbox { await $0.reply(kind, client: $1, reactivate: model.reactivateInbox) }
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
/// A message is drawn as the session draws a reply: its Markdown blocks built into one reply document
/// (`ReplyDocumentBuilder`), drawn by the reply's text view (`ReplyNativeTextView`), which draws code blocks, rules and
/// tables, keeps one selection through all of them, and draws only the lines on screen.
///
/// The sizes come from one TextKit layout kept per message, set up as the reply's text view sets up its own (TextKit
/// 1, no line fragment padding), so a size is the one the view draws at. The lazy stack of older messages asks every
/// row again for its estimates when the width changes, and the stacks around a row ask for its ideal width as well
/// as its size at the width they offer. A width that breaks every line where a kept layout did costs a lookup; a new
/// width is laid out at once, across the cores, for every message in the same kind of bubble.
@MainActor final class InboxTextSizes {
    /// Which document an entry holds: a message keeps its text once sent, and the palette's appearance sets its
    /// fonts and colours. The bubble a message is drawn in sets the width it is offered.
    struct Key: Hashable {
        let id: String
        let appearance: String
        let bubble: Bubble

        init(id: String, appearance: String, bubble: Bubble = .seat) {
            self.id = id
            self.appearance = appearance
            self.bubble = bubble
        }

        init(_ message: InboxMessage, appearance: String) {
            let bubble: Bubble = !message.options.isEmpty ? .card : message.isFromOwner ? .mine : .seat
            self.init(id: message.id, appearance: appearance, bubble: bubble)
        }
    }

    /// The kinds of bubble, each with its own padding: every message of one kind is offered the same width.
    enum Bubble: Hashable {
        case mine
        case seat
        case card
    }

    /// One message's document, its TextKit stack and the layouts it made. A text storage and layout manager that no
    /// view uses can run on any thread; an entry is used by one thread at a time, the main actor or one worker of
    /// `layOut(_:width:)` while the main actor waits for it.
    private final class Entry: @unchecked Sendable {
        let document: ReplyDocument
        /// A code block or a table spans the reading column, as in a reply, so the message takes every width it is
        /// offered rather than the width of its widest line.
        let fills: Bool
        /// The width a message that fills is laid out at for its ideal size.
        private let fillWidth: CGFloat
        private let storage = NSTextStorage()
        private let layout = NSLayoutManager()
        private let container = NSTextContainer(size: .zero)
        /// Layouts made, newest last; an infinite width holds the ideal size.
        private var measured: [Measured] = []

        init(document: ReplyDocument, fillWidth: CGFloat) {
            self.document = document
            self.fillWidth = fillWidth
            fills = !document.codes.isEmpty || !document.tables.isEmpty
            inboxTextKit(storage, layout, container)
            storage.setAttributedString(document.text)
        }

        /// The size at `width` if a kept layout breaks every line there.
        func held(at width: CGFloat) -> CGSize? {
            guard let size = measured.last(where: { $0.holds(at: width) })?.size else { return nil }
            return fills && width.isFinite ? CGSize(width: width, height: size.height) : size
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
            // A table takes the width of its line, so a message that fills has the reading column's width for its
            // ideal size.
            let laidOut = width.isFinite ? width : fills ? fillWidth : .greatestFiniteMagnitude
            container.containerSize = CGSize(width: laidOut, height: .greatestFiniteMagnitude)
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container)
            let widest = widestLine(used: used)
            let made = Measured(offered: width, laidOut: laidOut, widestLine: widest,
                                size: CGSize(width: fills ? laidOut : ceil(widest), height: ceil(used.height)))
            if measured.count >= InboxTextSizes.maximumLayouts { measured.removeFirst() }
            measured.append(made)
            return made
        }

        /// The narrowest width that keeps every line: a list item's or a quote's line also needs the room its
        /// paragraph keeps free at the trailing edge.
        private func widestLine(used: CGRect) -> CGFloat {
            var widest = used.width
            let glyphs = layout.glyphRange(for: container)
            layout.enumerateLineFragments(forGlyphRange: glyphs) { _, line, _, range, _ in
                let character = self.layout.characterIndexForGlyph(at: range.location)
                guard character < self.storage.length,
                      let style = self.storage.attribute(.paragraphStyle, at: character, effectiveRange: nil) as? NSParagraphStyle,
                      style.tailIndent < 0 else { return }
                widest = max(widest, line.maxX - style.tailIndent)
            }
            return widest
        }
    }

    /// One layout: the width offered, the width it was laid out at, the widest line it made, and the size it
    /// answered. Only the ideal size of a message that fills is laid out at another width than the one offered.
    struct Measured {
        let offered: CGFloat
        let laidOut: CGFloat
        let widestLine: CGFloat
        let size: CGSize

        /// Whether a layout at `offered` breaks every line where this one did. TextKit fills each line in turn with
        /// what fits, so a width no wider than this one's, and no narrower than its widest line, still fits every
        /// line and still has no room for the word that went to the next.
        func holds(at width: CGFloat) -> Bool {
            width == offered || (widestLine <= width && width <= laidOut)
        }
    }

    /// The ideal width of a message with a code block or a table: the reading column's, or the column's default
    /// when the column has no limit.
    static var fillWidth: CGFloat { Theme.chatMaxWidth.isFinite ? Theme.chatMaxWidth : 820 }

    /// The most messages kept; a conversation with more starts over.
    static let maximumMessages = 400
    /// The most layouts kept per message: enough for a drag back and forth over the same widths.
    nonisolated static let maximumLayouts = 16
    private var entries: [Key: Entry] = [:]
    #if DEBUG
    /// Text layouts made, for tests.
    private(set) var layouts = 0
    /// Documents built, and the main actor's time in building, measuring and laying out, for the cost tests.
    static var built = 0
    static var mainTime: Duration = .zero
    /// The part of `mainTime` spent building documents, the new widths laid out, and the layouts they made.
    static var buildTime: Duration = .zero
    static var widths = 0
    static var laidOut = 0
    #endif

    private func entry(_ text: String, key: Key, palette: ReplyPalette) -> Entry {
        if let held = entries[key] { return held }
        if entries.count >= Self.maximumMessages { entries.removeAll(keepingCapacity: true) }
        #if DEBUG
        Self.built += 1
        #endif
        let entry = Entry(document: inboxDocument(text, palette: palette), fillWidth: Self.fillWidth)
        entries[key] = entry
        return entry
    }

    /// Builds the documents of the messages it does not hold yet, each on its own core, so a pass that asks every
    /// row of a long conversation for its size builds none of them one after another on the main actor.
    func prepare(_ messages: some Collection<InboxMessage>, palette: ReplyPalette) {
        #if DEBUG
        let start = ContinuousClock.now
        defer { Self.mainTime += start.duration(to: .now) }
        #endif
        let missing = messages.filter { !$0.text.isEmpty && entries[Key($0, appearance: palette.appearance)] == nil }
        guard !missing.isEmpty else { return }
        if entries.count + missing.count > Self.maximumMessages { entries.removeAll(keepingCapacity: true) }
        #if DEBUG
        let buildStart = ContinuousClock.now
        defer { Self.buildTime += buildStart.duration(to: .now) }
        #endif
        let built = Self.build(missing.map(\.text), palette: palette, fillWidth: Self.fillWidth)
        for (message, entry) in zip(missing, built) {
            entries[Key(message, appearance: palette.appearance)] = entry
        }
        #if DEBUG
        Self.built += built.count
        #endif
    }

    private nonisolated static func build(_ texts: [String], palette: ReplyPalette, fillWidth: CGFloat) -> [Entry] {
        let built = UnsafeMutableBufferPointer<Entry?>.allocate(capacity: texts.count)
        built.initialize(repeating: nil)
        defer { built.deallocate() }
        DispatchQueue.concurrentPerform(iterations: texts.count) { index in
            built[index] = Entry(document: inboxDocument(texts[index], palette: palette), fillWidth: fillWidth)
        }
        return built.map { $0! }
    }

    /// The message's document for the text view; the same object on every pass, so the view applies nothing again.
    func document(of text: String, key: Key, palette: ReplyPalette) -> ReplyDocument {
        entry(text, key: key, palette: palette).document
    }

    /// The size of this message's text at `width`, or its ideal size for an infinite width.
    func size(of text: String, key: Key, palette: ReplyPalette, width: CGFloat) -> CGSize {
        #if DEBUG
        let start = ContinuousClock.now
        defer { Self.mainTime += start.duration(to: .now) }
        #endif
        let entry = entry(text, key: key, palette: palette)
        if let held = entry.held(at: width) { return held }
        // The lazy stack asks every message for a new width in the same pass, so every message drawn in the same
        // kind of bubble, and so offered the same width, is laid out at it now, each on its own core; the main
        // actor waits for the slowest. This walks the conversation because the stack will.
        let sameBubble = entries.filter { $0.key.bubble == key.bubble }.map(\.value)
        let made = Self.layOut(sameBubble, width: width)
        #if DEBUG
        layouts += made
        Self.widths += 1
        Self.laidOut += made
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

/// Connects a TextKit 1 stack set up as the reply's text view sets its lines: no line fragment padding.
func inboxTextKit(_ storage: NSTextStorage, _ layout: NSLayoutManager, _ container: NSTextContainer) {
    container.lineFragmentPadding = 0
    storage.addLayoutManager(layout)
    layout.addTextContainer(container)
}

/// A message's Markdown blocks as the reader draws them: every block a reply draws as text. The reader keeps one
/// text view per message, so an image or a chart, which a reply draws in a view of its own, is drawn as text: an
/// image as a link to it, a chart as its source in a code block.
nonisolated func inboxBlocks(_ text: String) -> [MarkdownBlock] {
    MarkdownBlock.parse(text).map { block in
        switch block {
        case .image(let alt, let url): .paragraph("[\(alt.isEmpty ? url : alt)](\(url))")
        case .visualization(let reference): .code(nil, reference.marker)
        default: block
        }
    }
}

/// A message's text built as a reply's document from its blocks, in the palette's fonts and colours. File paths are
/// linked by the session's rules (`FileLink`). A palette lacking a font or colour the text needs, which the reply
/// palette never does, gives the plain text.
func inboxDocument(_ text: String, palette: ReplyPalette) -> ReplyDocument {
    guard let document = ReplyDocumentBuilder.prepared(inboxBlocks(text), palette: palette) else {
        return ReplyDocument(text: NSAttributedString(string: text, attributes: [
            .font: AppFont.platform(size: Theme.content), .foregroundColor: NSColor.labelColor,
        ]))
    }
    // A reply links a slash command in inline code to its session; the inbox has none, so it stays inline code.
    var commands: [NSRange] = []
    document.text.enumerateAttribute(.link, in: NSRange(location: 0, length: document.text.length)) { value, range, _ in
        if (value as? URL)?.scheme == CommandLink.scheme { commands.append(range) }
    }
    guard !commands.isEmpty else { return document }
    let text = NSMutableAttributedString(attributedString: document.text)
    for range in commands {
        text.removeAttribute(.link, range: range)
        text.removeAttribute(.underlineStyle, range: range)
        if let color = palette.color(Theme.foreground) { text.addAttribute(.foregroundColor, value: color, range: range) }
    }
    return ReplyDocument(text: NSAttributedString(attributedString: text), codes: document.codes, tables: document.tables)
}

/// A message's document in the reply's read-only, selectable text view, placed at the size `InboxTextFrame`
/// measured. A table's grid gets the palette, as a reply's does.
struct InboxMessageText: NSViewRepresentable {
    let document: ReplyDocument
    let palette: ReplyPalette
    let openLink: (URL) -> Void

    func makeCoordinator() -> ReplyTextCoordinator { ReplyTextCoordinator() }

    func makeNSView(context: Context) -> ReplyTextHostView { ReplyTextHostView(coordinator: context.coordinator) }

    func updateNSView(_ host: ReplyTextHostView, context: Context) {
        context.coordinator.openLink = openLink
        context.coordinator.tablePalette = document.tables.isEmpty ? nil : palette
        host.update(document)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView host: ReplyTextHostView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}

/// Sizes the message text from the conversation's kept measurements and places its text view in that size.
struct InboxTextFrame: Layout {
    let sizes: InboxTextSizes
    let text: String
    let key: InboxTextSizes.Key
    let palette: ReplyPalette

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // No width offered asks for the ideal size, kept under an infinite width.
        let width = proposal.width ?? .infinity
        guard width > 0 else { return .zero }
        return MainActor.assumeIsolated { sizes.size(of: text, key: key, palette: palette, width: width) }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// A run of the open conversation's messages, compared by value. A scroll step can run the conversation's `body`
/// again, and a message arriving changes only the newer run, so the older messages'
/// run is left alone and their lazy stack keeps the height it estimated. Updated, the stack estimated its rows
/// again: everything below it moved, at an unchanged offset, by 119 points when a message arrived and by hundreds
/// to thousands on a wheel step, so he lost his place.
private struct InboxMessageRows: View, Equatable {
    let messages: ArraySlice<InboxMessage>
    var thread: String? = nil
    var marker: String? = nil
    let textSizes: InboxTextSizes
    let palette: ReplyPalette

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.thread == b.thread && a.marker == b.marker && a.messages == b.messages && a.textSizes === b.textSizes && a.palette.appearance == b.palette.appearance
    }

    var body: some View {
        // The run's documents are built together, across the cores, before its rows ask for their sizes. The
        // store is a cache no view observes, so filling it invalidates nothing.
        let _ = textSizes.prepare(messages, palette: palette)
        ForEach(messages) { m in
            InboxMessageRow(message: m, textSizes: textSizes, palette: palette)
                .background {
                    if let thread, marker == m.id {
                        InboxReadReceipt(thread: thread, message: m.id)
                    }
                }
        }
    }
}

/// One message row, with what the store derived for it: whether it is the open card question, and the option his
/// answer chose.
private struct InboxMessageRow: View {
    let message: InboxMessage
    let textSizes: InboxTextSizes
    let palette: ReplyPalette
    @Environment(AppModel.self) private var model

    var body: some View {
        let inbox = model.inbox
        InboxMessageView(message: message, open: message.id == inbox.openQuestion?.id,
                         answered: inbox.openAnswers[message.id], textSizes: textSizes, palette: palette)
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
        case project, sort, search, write
        /// A heading of Project sort: the project's title, or nil for "Other".
        case groupHeading(String?, withCoFounder: Bool)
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
    /// The option this answer of his chose, from the store.
    let answered: InboxOption?
    /// The conversation's measured text sizes.
    let textSizes: InboxTextSizes
    /// The fonts and colours of the appearance the conversation is drawn in.
    let palette: ReplyPalette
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
                let key = InboxTextSizes.Key(message, appearance: palette.appearance)
                InboxTextFrame(sizes: textSizes, text: message.text, key: key, palette: palette) {
                    InboxMessageText(document: textSizes.document(of: message.text, key: key, palette: palette),
                                     palette: palette, openLink: { openURL($0) })
                }
                .modifier(InboxColumnProbe(target: .messageText(message.id)))
            }
            if !message.options.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(message.options, id: \.n) { o in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("\(o.n)").font(.ui(size: Theme.content, weight: .medium))
                                .foregroundStyle(open ? Theme.accent : Theme.muted).frame(width: 18, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(o.text).font(.ui(size: Theme.content)).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                InboxOptionDetails(option: o)
                            }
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
            if !message.options.isEmpty && !message.files.isEmpty {
                Text("Evidence for the whole card").font(.subheadline.weight(.semibold))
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

/// Constructing a text binding can read its initial value. Keep that read and Send inside the composer.
private struct InboxReplyComposer: View {
    let conversation: InboxConversation
    let question: InboxMessage?
    var focus: FocusState<InboxFocus?>.Binding
    let reply: (InboxSendKind) -> Void
    @Environment(AppModel.self) private var model

    private var deliveryEnabled: Bool {
        conversation.replyRoute?.kind != .unavailable && model.inbox.canActOnConversation
    }

    /// The reply box, kept as this conversation's draft in the store.
    private var text: Binding<String> {
        let drafts = model.inbox.drafts
        let id = conversation.id
        return Binding(get: { drafts.reply(id) }, set: { drafts.setReply($0, for: id) })
    }

    private func replyPlaceholder(question: InboxMessage?) -> String {
        if conversation.replyRoute?.kind == .unavailable {
            return String(localized: "Reply", bundle: AppBuild.resources)
        }
        let recipient = conversation.replyRoute?.name ?? conversation.seat
        return question == nil
            ? String(localized: "Reply to \(recipient)…", bundle: AppBuild.resources)
            : String(localized: "Reply to \(recipient), or a note for your answer…", bundle: AppBuild.resources)
    }

    var body: some View {
        #if DEBUG
        let _ = InboxBuildProbe.count(\.composer, in: model.inbox)
        #endif
        let canSend = deliveryEnabled && model.inbox.drafts.conversationsWithDrafts.contains(conversation.id)
        VStack(alignment: .leading, spacing: 8) {
            if let failure = model.inbox.detailFailure {
                HStack {
                    Text(verbatim: failure).font(.ui(size: 12)).foregroundStyle(Theme.destructive)
                    Button("Try Again") { model.openInboxConversation(conversation.id, order: model.keyboard.readerOrder) }
                }
            } else if let failure = model.inbox.replyFailure {
                Text(verbatim: failure).font(.ui(size: 12)).foregroundStyle(Theme.destructive)
            }
            InboxReplyNotice(route: conversation.replyRoute)
                .font(.ui(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            if let question {
                HStack(spacing: 6) {
                    Text("Answer").font(.ui(size: 12)).foregroundStyle(Theme.muted)
                    ForEach(question.options, id: \.n) { o in
                        Button("\(o.n)") { model.answerInboxCard(o.n) }
                            .font(.ui(size: 13, weight: .medium))
                            .help(o.text)
                            .disabled(!deliveryEnabled)
                            .focusable()
                            .focused(focus, equals: .option(o.n))
                    }
                    if conversation.replyRoute?.kind != .unavailable {
                        Text("or press its number; the text below goes with it as a note")
                            .font(.ui(size: 11)).foregroundStyle(Theme.extraMuted).lineLimit(1)
                    }
                }
            }
            InboxTextBox(text: text, placeholder: replyPlaceholder(question: question), focus: focus,
                         editingDraftOnly: { model.inbox.needsDetail }, send: reply)
                .modifier(InboxColumnProbe(target: .replyBox))
            HStack(spacing: 10) {
                InboxSendButton(enabled: canSend, busy: model.inbox.busy, focus: focus, route: conversation.replyRoute) { reply(.archiving) }
                Spacer()
                if !model.inbox.openIsClosed {
                    Button("Archive") { model.archiveInboxConversation() }
                        .help("Archive the conversation and return to the list (e)")
                        .disabled(!model.inbox.canActOnConversation)
                        .focusable()
                        .focused(focus, equals: .done)
                }
            }
        }
        .padding(.vertical, 12)
        .modifier(InboxColumn())
    }
}

/// The Send button moves the conversation to Archive, as Return in the text box does.
private struct InboxSendButton: View {
    let enabled: Bool
    let busy: Bool
    var focus: FocusState<InboxFocus?>.Binding
    var route: InboxReplyRoute? = nil
    let send: () -> Void

    private var helpText: String {
        let keys = String(localized: "Return sends and archives the conversation. Command-Return sends and keeps it open for another message. Shift-Return starts a new line.", bundle: AppBuild.resources)
        if let route, route.kind != .active { return keys }
        return String(localized: "The seat sees it within seconds and keeps working", bundle: AppBuild.resources) + " " + keys
    }

    var body: some View {
        Button(action: send) { Text("Send").font(.ui(size: 13, weight: .medium)) }
            .buttonStyle(.borderedProminent).tint(Theme.accent)
            .disabled(!enabled || busy)
            .help(helpText)
            .focusable()
            .focused(focus, equals: .send)
    }
}

/// A multi-line text box with a placeholder. Return sends and archives, Command-Return sends and keeps the
/// conversation, Shift-Return is a new line.
private struct InboxTextBox: View {
    @Binding var text: String
    let placeholder: String
    var focus: FocusState<InboxFocus?>.Binding
    var minHeight: CGFloat = 64
    var editingDraftOnly: () -> Bool = { false }
    let send: (InboxSendKind) -> Void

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
                    // A Return typed into a held draft belongs to the editor. A repeat cannot send it later.
                    guard !editingDraftOnly(), key.phase != .repeat else { return .ignored }
                    // Leave Shift-Return and marked text to the editor, as the session composer does.
                    guard !key.modifiers.contains(.shift), !inputMethodComposing() else { return .ignored }
                    send(key.modifiers.contains(.command) ? .keeping : .archiving)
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
    /// Resolve the tab order on Tab so the reader does not observe edits to the reply.
    func inboxKeyboard(_ focus: FocusState<InboxFocus?>.Binding, focused: InboxFocus?, order: @escaping () -> [InboxFocus],
                       press: @escaping (InboxFocus) -> Bool, step: @escaping (InboxFocus, Int) -> Bool) -> some View {
        // Shift+Tab arrives as the back-tab character.
        onKeyPress(keys: [.tab, KeyEquivalent("\u{19}")], phases: [.down, .repeat]) { key in
            let backward = key.modifiers.contains(.shift) || key.key == KeyEquivalent("\u{19}")
            focus.wrappedValue = InboxTabOrder.next(after: focused, in: order(), backward: backward)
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
                inboxSeatChoices(model.inbox.recipients)
            }
            .focusable()
            .focused($focus, equals: .to)
            TextField("Subject", text: field(\.subject)).textFieldStyle(.roundedBorder).font(.ui(size: Theme.base))
                .focused($focus, equals: .subject)
            InboxTextBox(text: field(\.text), placeholder: String(localized: "Message", bundle: AppBuild.resources),
                         focus: $focus, minHeight: 160, send: send)
            HStack(spacing: 10) {
                InboxSendButton(enabled: hasMessage, busy: model.inbox.busy, focus: $focus) { send(.archiving) }
                Spacer()
            }
            Spacer()
        }
        .padding(.vertical, 20)
        .modifier(InboxColumn())
        .inboxKeyboard($focus, focused: focused,
                       order: { InboxTabOrder.write(canSend: hasMessage && !model.inbox.busy) },
                       press: press, step: step)
        .inboxNavKeys($focus, focused: focused)
        // The form opens with the keyboard in To, and ⌘N puts it back there while the form is shown.
        .onAppear { focus = .to }
        .onChange(of: model.inbox.newMessageRequests) { focus = .to }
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

    private var hasMessage: Bool { model.inbox.canWrite }

    /// Space on a focused control: presses a button, or moves the To pop-up to its next choice.
    private func press(_ target: InboxFocus) -> Bool {
        switch target {
        case .to: field(\.seat).wrappedValue = cycledChoice(model.inbox.recipientNames, from: model.inbox.selectedRecipient, by: 1)
        case .send: if hasMessage && !model.inbox.busy { send(.archiving) } else { return false }
        case .subject, .text, .done, .option: return false
        }
        return true
    }

    /// The arrow keys on the focused To pop-up move its choice.
    private func step(_ target: InboxFocus, by offset: Int) -> Bool {
        guard target == .to else { return false }
        field(\.seat).wrappedValue = cycledChoice(model.inbox.recipientNames, from: model.inbox.selectedRecipient, by: offset)
        return true
    }

    /// Sends the new message. An archiving send files the conversation it starts in Archive and shows the index; a
    /// keeping send opens its reader in the inbox, with the keys in the reply box.
    private func send(_ kind: InboxSendKind) {
        guard hasMessage, !model.inbox.busy, !inputMethodComposing() else { return }
        model.sendFromInbox { await $0.write(kind, client: $1) }
    }
}

#endif
