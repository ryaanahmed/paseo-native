import PaseoKit
import SwiftUI

/// A link in a message: a file path opens as a file tab on the inbox's host; anything else goes to the system.
@MainActor final class InboxLinks {
    let action: OpenURLAction

    init(model: AppModel) {
        action = OpenURLAction { [weak model] url in
            model?.openInboxLink(url) == true ? .handled : .systemAction
        }
    }
}

struct InboxIndexRowContent: View {
    let row: InboxIndexRow

    @ViewBuilder var body: some View {
        switch row.item {
        case .conversation(let c):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(c.subject).font(.ui(size: 13)).lineLimit(1)
                    Spacer(minLength: 8)
                    if let location = row.searchLocation {
                        Text(location == .inbox ? "Inbox" : "Archive")
                            .font(.ui(size: 11)).foregroundStyle(Theme.muted).fixedSize()
                    }
                    InboxDraftMark(id: c.id)
                    if let at = c.updatedAt { InboxTime(date: at).font(.ui(size: 11)).foregroundStyle(Theme.muted) }
                }
                HStack(spacing: 6) {
                    Text(c.seat)
                    if let progress = c.progressLabel {
                        Text(verbatim: "·")
                        Text(verbatim: progress).layoutPriority(1)
                    }
                    if !c.snippet.isEmpty {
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
        }
    }
}

/// Only the marks observe drafts starting and ending. Typing within a draft leaves them alone.
private struct InboxDraftMark: View {
    let id: String
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.inbox.drafts.conversationsWithDrafts.contains(id) {
            Text("draft").font(.ui(size: 11)).foregroundStyle(Theme.accent)
        }
    }
}

/// The index's mark column: a dot while the row waits on him, and a card's mark. Each mark keeps its slot, so the
/// rows' text lines up whichever marks they carry.
struct InboxMarks: View {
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

#if DEBUG
/// Count actual builds in one offscreen window, even when another suite mounts an inbox.
@MainActor final class InboxBuildProbe {
    static var recording: InboxBuildProbe?
    let inbox: InboxModel
    var index = 0
    var rows = 0
    var headers = 0
    var lists = 0
    var actions = 0
    var menus = 0
    var entries = 0
    var sortMenus = 0
    var headings = 0
    var reader = 0
    var composer = 0

    init(_ inbox: InboxModel) { self.inbox = inbox }

    static func count(_ key: ReferenceWritableKeyPath<InboxBuildProbe, Int>, in inbox: InboxModel) {
        guard let recording, recording.inbox === inbox else { return }
        recording[keyPath: key] += 1
    }
}
#endif

/// Parent updates keep the native picker mounted. Its own observation of projects refreshes the choices.
struct InboxProjectPicker: View, Equatable {
    let inbox: InboxModel

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.inbox === rhs.inbox }

    var body: some View {
        #if DEBUG
        let _ = InboxBuildProbe.count(\.menus, in: self.inbox)
        #endif
        let projects = self.inbox.projects
        @Bindable var inbox = self.inbox
        Picker("Project", selection: $inbox.project) {
            Text("All").tag(nil as InboxProject?)
            if !projects.active.isEmpty { Section("Active") { choices(projects.active) } }
            if !projects.paused.isEmpty { Section("Paused") { choices(projects.paused) } }
            if !projects.finished.isEmpty { Section("Finished") { choices(projects.finished) } }
        }
        .pickerStyle(.menu)
        .lineLimit(1)
    }

    private func choices(_ entries: [InboxProjects.Entry]) -> some View {
        ForEach(entries) { entry in
            #if DEBUG
            let _ = InboxBuildProbe.count(\.entries, in: inbox)
            #endif
            Text(verbatim: entry.title).tag(Optional(entry.id))
        }
    }
}

/// The index's order: Newest first, Oldest first or Project. Like the project menu it compares equal while the store
/// is the same, so a poll, typing or a changed row never builds it again; its own read of the sort redraws it when the
/// choice changes.
///
/// On the Mac it takes the widest of three forms that fits the width the header offers: "Sort" and the current
/// choice, the choice alone, then an icon. Each form is a menu of the same choices, named Sort for VoiceOver.
struct InboxSortPicker: View, Equatable {
    let inbox: InboxModel

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.inbox === rhs.inbox }

    var body: some View {
        #if DEBUG
        let _ = InboxBuildProbe.count(\.sortMenus, in: self.inbox)
        #endif
        @Bindable var inbox = self.inbox
        #if os(macOS)
        ViewThatFits(in: .horizontal) {
            picker($inbox.sort)
                .pickerStyle(.menu)
                .fixedSize()
            picker($inbox.sort)
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            Menu {
                picker($inbox.sort).pickerStyle(.inline)
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }
            .accessibilityLabel(Text("Sort"))
            .accessibilityValue(Self.title(inbox.sort))
            .fixedSize()
        }
        .help("The order of the list")
        #else
        // The phone gives it a list row of its own, which always has room for its label and choice.
        picker($inbox.sort)
            .pickerStyle(.menu)
        #endif
    }

    /// The choices, styled where each form uses them: a menu of its own, or inline in the icon's menu.
    private func picker(_ sort: Binding<InboxSort>) -> some View {
        Picker("Sort", selection: sort) {
            ForEach(InboxSort.allCases, id: \.self) { choice in
                Self.title(choice).tag(choice)
            }
        }
        .lineLimit(1)
    }

    static func title(_ sort: InboxSort) -> Text {
        switch sort {
        case .newest: Text("Newest first")
        case .oldest: Text("Oldest first")
        case .project: Text("Project")
        }
    }
}

/// The button to the bounded list's earlier or later page, named for what that page holds in this order.
func inboxPageTitle(later: Bool, sort: InboxSort) -> String {
    switch (sort, later) {
    case (.newest, false), (.oldest, true): String(localized: "Show newer", bundle: AppBuild.resources)
    case (.newest, true), (.oldest, false): String(localized: "Show older", bundle: AppBuild.resources)
    case (.project, false): String(localized: "Show previous", bundle: AppBuild.resources)
    case (.project, true): String(localized: "Show next", bundle: AppBuild.resources)
    }
}

/// What an empty index says: the filter kept nothing, Archive (or its No response list) is empty, or nothing waits.
func inboxEmptyText(filtered: Bool, done: Bool, archiveFilter: InboxArchiveFilter, project: String? = nil) -> String {
    if filtered { return String(localized: "Nothing matches the filter", bundle: AppBuild.resources) }
    if let project {
        let text = inboxEmptyText(filtered: false, done: done, archiveFilter: archiveFilter)
        return "\(project) · \(text)"
    }
    if !done { return String(localized: "Nothing waiting", bundle: AppBuild.resources) }
    switch archiveFilter {
    case .all: return String(localized: "No conversations in Archive", bundle: AppBuild.resources)
    case .noResponse: return String(localized: "No mail waiting for a response", bundle: AppBuild.resources)
    }
}

func seatStatusText(_ status: InboxSeatStatus) -> String {
    switch status {
    case .midTurn: String(localized: "mid-turn, delivers when it ends", bundle: AppBuild.resources)
    case .idle: String(localized: "idle", bundle: AppBuild.resources)
    }
}

/// Today's messages show the time; older ones the date.
struct InboxTime: View {
    let date: Date

    var body: some View {
        if Calendar.current.isDateInToday(date) {
            Text(date, format: .dateTime.hour().minute())
        } else {
            Text(date, format: .dateTime.day().month(.abbreviated))
        }
    }
}

/// Under a message of his: "waiting" while the daemon holds it for the seat's turn to end, "seen" and the time
/// once it entered the seat's session. A message without the field has no mark.
struct InboxReceiptMark: View {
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

@ViewBuilder func inboxSeatChoices(_ seats: [InboxSeat]) -> some View {
    Text("Choose a recipient").tag("")
    ForEach(seats) { seat in
        Text(seat.name).tag(seat.name)
    }
}

/// Both readers keep the composer visible while the card's options scroll.
struct InboxReplyNotice: View {
    let route: InboxReplyRoute?

    var body: some View {
        if let route {
            switch route.kind {
            case .active:
                EmptyView()
            case .intake:
                Label("The original sender is no longer active. Replies and answers go to \(route.name).", systemImage: "arrowshape.turn.up.right")
            case .paused:
                Label("Your reply or answer goes to \(route.name) and reactivates the project for discussion. Existing holds stay in place.", systemImage: "pause.circle")
            case .unavailable:
                Label("You can’t send a reply or answer right now.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.destructive)
            }
        }
    }
}

/// Keep file taps separate from the button that submits an answer.
struct InboxOptionDetails: View {
    let option: InboxOption
    @Environment(AppModel.self) private var model

    var body: some View {
        if let note = option.note {
            Text(note).font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        ForEach(option.files, id: \.self) { path in
            if TimelineRow.isImagePath(path), let host = model.inboxHost {
                InboxOptionImage(path: path, host: host).id(ObjectIdentifier(host))
            }
            Button { model.openInboxFile(path) } label: {
                Label(path, systemImage: "doc").font(.footnote).lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.plain).foregroundStyle(Theme.accentBright)
        }
    }
}

/// Read absolute paths on the inbox host through the shared thumbnail cache.
private struct InboxOptionImage: View {
    let path: String
    @State private var reader: HostFileReader

    init(path: String, host: HostStore) {
        self.path = path
        _reader = State(initialValue: HostFileReader(cacheScope: host.id) { path in
            guard path.hasPrefix("/") else { return nil }
            let file = path as NSString
            return try? await host.readFile(cwd: file.deletingLastPathComponent, path: file.lastPathComponent,
                                            maxBytes: 20 * 1024 * 1024).data
        })
    }

    var body: some View {
        MarkdownImage(alt: path, url: path)
            .environment(\.hostFileReader, reader)
    }
}
