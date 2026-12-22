import Foundation
import PaseoKit

// Carries out what a nav key asks: each action is a few lookups in content the store already holds (the
// sidebar's groups, the inbox's groups, the Seats page) and one navigation or one scroll request. Nothing here
// runs per frame; the lists are walked once per key press.

extension Notification.Name {
    /// The open Inbox conversation puts the keyboard in its reply box.
    static let focusInboxReply = Notification.Name("paseo.focusInboxReply")
    /// The Inbox's index puts the keyboard in its filter.
    static let focusInboxFilter = Notification.Name("paseo.focusInboxFilter")
    /// An explicit list arrival dismisses the search field's focus, even when its text is already empty.
    static let dismissInboxFilter = Notification.Name("paseo.dismissInboxFilter")
}

extension AppModel {
    /// The page in the detail column, as the keys read it.
    var navMainPage: NavMainPage {
        switch destination {
        case .agent: .timeline
        case .inbox: inbox.isShown ? (inbox.selection == nil ? .inbox : .inboxReader) : .other
        case .seats: inbox.isShown ? (inbox.selection == nil ? .seats : .inboxReader) : .other
        default: .other
        }
    }

    func performNav(_ action: NavAction) {
        let keys = keyboard
        switch action {
        case .openInbox:
            showInboxList(archive: false)
        case .openArchive:
            showInboxList(archive: true)
        case .openSeats:
            guard inbox.isShown else { return }
            openSeats()
            keys.pane = .main
            if keys.seatRow == nil { keys.seatRow = seats.workshop.rowIDs.first }
        case .move(let delta):
            moveHighlight(by: delta)
        case .scroll(let move):
            if navMainPage == .inboxReader { keys.readerScrolls?.request(move) } else { shownTimeline?.scrolls.request(move) }
        case .first, .last:
            let last = action == .last
            switch navMainPage {
            case .timeline:
                if last { shownTimeline?.bottom.request() } else { shownTimeline?.scrolls.request(.top) }
            case .inbox:
                let rows = navInboxRows
                keys.inboxRow = last ? rows.last : rows.first
            case .inboxReader:
                // Past the end of the content, which the reader's scroll stops at.
                keys.readerScrolls?.request(last ? .points(.greatestFiniteMagnitude) : .top)
            case .seats:
                let rows = seats.workshop.rowIDs
                keys.seatRow = last ? rows.last : rows.first
            case .other:
                break
            }
        case .activate:
            activateHighlight()
        case .focus(let pane):
            keys.pane = pane
            if pane == .sidebar {
                // The sidebar takes the keys at the session shown, else where the highlight was, else at the top.
                let rows = navSidebarRows
                keys.sidebarRow = rows.first { !$0.isChild && (navRowIsSelected($0) || destination == .agent($0.ref)) }
                    ?? rows.first { $0.id == keys.sidebarRow?.id } ?? rows.first
            } else if navMainPage == .inbox, !(keys.inboxRow.map({ navInboxRows.contains($0) }) ?? false) {
                keys.inboxRow = defaultInboxRow()
            } else if navMainPage == .seats, keys.seatRow == nil {
                keys.seatRow = seats.workshop.rowIDs.first
            }
        case .nextAttention(let direction):
            keys.lastJump = direction
            jumpToAttention(direction)
        case .repeatJump:
            if let direction = keys.lastJump { jumpToAttention(direction) }
        case .reply:
            keys.pane = .main
            switch navMainPage {
            case .timeline: NotificationCenter.default.post(name: .focusComposer, object: nil)
            case .inboxReader: if case .conversation = inbox.selection { NotificationCenter.default.post(name: .focusInboxReply, object: nil) }
            default: break
            }
        case .cyclePane(let direction):
            // The window's key monitor moves the keyboard into and out of the right pane; here the shown panes
            // are the sidebar and the main pane.
            performNav(.focus(NavKeys.nextPane(from: keys.pane, shown: [.sidebar, .main], direction: direction)))
        case .filterIndex:
            keys.pane = .main
            NotificationCenter.default.post(name: .focusInboxFilter, object: nil)
        case .toggleDone:
            inbox.showDone.toggle()
            keys.pane = .main
            keys.inboxRow = nil
        case .nextConversation(let direction):
            // The order the index had when the reader opened; a conversation opened from elsewhere (the Seats page)
            // walks the index as it is now.
            guard case .conversation(let id) = inbox.selection else { return }
            let order = keys.readerOrder.contains(id) ? keys.readerOrder : inboxGroups.index.conversationIds
            guard let next = InboxIndex.step(from: id, in: order, by: direction) else { return }
            openInboxConversation(next, order: order)
        case .backToIndex:
            keys.pane = .main
            if case .conversation(let id) = inbox.selection { keys.inboxRow = "c:" + id }
            inbox.showIndex()
        case .answer(let option):
            answerInboxCard(option)
        case .archive:
            archiveInboxConversation()
        case .toggleFilePanel:
            toggleInboxFilePanel()
        case .showShortcuts:
            NotificationCenter.default.post(name: .showShortcuts, object: nil)
        case .leaveText:
            // The key monitor leaves the field; the pane that takes the keys is the page in front.
            keys.pane = .main
        }
    }

    // MARK: The lists

    /// The sidebar's rows as j and k walk them, skipping what the sidebar's collapsed groups hide.
    var navSidebarRows: [NavSidebarRow] {
        let content = sidebar
        return KeyboardNavigation.sidebarRows(groups: content.groups, collapsed: collapsedGroups, searching: !search.isEmpty,
                                              expandedSessionRows: expandedSessionRows,
                                              workspaceSessions: content.workspaceSessions) { serverId, agent in
            navIsSelected(serverId: serverId, agent: agent)
        }
    }

    var navInboxRows: [String] { inboxGroups.index.ids }

    /// The sidebar's test for its selected row: a workspace row while any of its tabs is shown, a session without a
    /// workspace while it is shown.
    private func navIsSelected(serverId: String, agent: Agent) -> Bool {
        if let ws = agent.workspaceId { return currentWorkspace == WorkspaceRef(serverId: serverId, workspaceId: ws) }
        return destination == .agent(AgentRef(serverId: serverId, agentId: agent.id))
    }

    private func navRowIsSelected(_ row: NavSidebarRow) -> Bool {
        guard let agent = self.agent(row.ref) else { return false }
        return navIsSelected(serverId: row.ref.serverId, agent: agent)
    }

    /// An explicit arrival at the Inbox or Archive list. A conversation open in the reader closes, and the index
    /// highlights it when it is on that list. Changing lists drops the highlight, as d does, so the first j or k
    /// starts at the top. Archive's No response filter stays as it was. From the reader the Inbox is already in
    /// front, so nothing is opened or polled.
    func showInboxList(archive: Bool, reveal: Bool = false) {
        guard inbox.isShown else { return }
        let keys = keyboard
        let listChanges = inbox.showDone != archive
        let hadFilter = !inbox.filter.isEmpty
        var row = listChanges || hadFilter ? nil : keys.inboxRow
        if case .conversation(let id) = inbox.selection {
            // A conversation still loading has no state to place it by; it is highlighted only on an unchanged list.
            let onList = inbox.open.map { $0.id == id && inbox.isInInbox($0) != archive } ?? !listChanges
            if onList { row = "c:" + id }
        }
        inbox.showDone = archive
        if inbox.selection != nil { inbox.showIndex() }
        inbox.filter = ""
        NotificationCenter.default.post(name: .dismissInboxFilter, object: self)
        if reveal || destination != .inbox { revealInbox() }
        keys.pane = .main
        keys.inboxRow = row ?? (listChanges || hadFilter ? nil : defaultInboxRow())
    }

    /// The Inbox's highlight when the keys first reach it: the open conversation, else the first row.
    private func defaultInboxRow() -> String? {
        if case .conversation(let id) = inbox.selection { return "c:" + id }
        return navInboxRows.first
    }

    private var shownTimeline: TimelineKeyTarget? {
        guard case .agent(let ref) = destination else { return nil }
        return keyboard.timeline(ref)
    }

    private func moveHighlight(by delta: Int) {
        let keys = keyboard
        if keys.pane == .sidebar {
            let rows = navSidebarRows
            let id = NavKeys.moved(from: keys.sidebarRow?.id, in: rows.map(\.id), by: delta)
            keys.sidebarRow = rows.first { $0.id == id }
            return
        }
        switch navMainPage {
        case .inbox: keys.inboxRow = NavKeys.moved(from: keys.inboxRow, in: navInboxRows, by: delta)
        case .seats: keys.seatRow = NavKeys.moved(from: keys.seatRow, in: seats.workshop.rowIDs, by: delta)
        case .timeline, .inboxReader, .other: break
        }
    }

    /// Enter: what a click on the highlighted row does. A session opened from the sidebar takes the main pane.
    private func activateHighlight() {
        let keys = keyboard
        if keys.pane == .sidebar {
            guard let row = keys.sidebarRow, navSidebarRows.contains(row) else { return }
            if row.isChild {
                revealDetail += 1
                open(row.ref)
            } else {
                openRow(row.ref)
            }
            keys.pane = .main
            return
        }
        switch navMainPage {
        case .inbox:
            guard let id = keys.inboxRow, let row = inboxGroups.index.rows.first(where: { $0.id == id }) else { return }
            openInboxRow(row)
        case .seats:
            guard let row = keys.seatRow else { return }
            if let thread = seats.workshop.needsYou.first(where: { "c:" + $0.id == row }) {
                openSeatConversation(thread.id)
            } else if seats.workshop.projects.contains(where: { $0.id == row }) {
                seats.workshop.select(row)
            }
        case .timeline, .inboxReader, .other:
            break
        }
    }

    /// J and K: opens the next or previous session with something new, and the sidebar's highlight follows it.
    private func jumpToAttention(_ direction: Int) {
        let content = sidebar
        let targets = KeyboardNavigation.attentionTargets(groups: content.groups, unread: content.unread)
        var current: (row: Int, ref: AgentRef)?
        if case .agent(let ref) = destination, let agent = self.agent(ref) {
            let key = Self.rowKey(serverId: ref.serverId, agent: agent)
            let rows = content.groups.flatMap(\.rows)
            if let row = rows.firstIndex(where: { Self.rowKey(serverId: $0.serverId, agent: $0.agent) == key }) {
                current = (row, ref)
            }
        }
        guard let next = KeyboardNavigation.nextAttention(targets, current: current, direction: direction) else { return }
        open(next)
        revealDetail += 1
        keyboard.pane = .main
        if let agent = self.agent(next) {
            let key = "row:" + Self.rowKey(serverId: next.serverId, agent: agent)
            if let row = navSidebarRows.first(where: { $0.id == key }) { keyboard.sidebarRow = row }
        }
    }
}
