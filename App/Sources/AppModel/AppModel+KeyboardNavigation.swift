import Foundation
import PaseoKit

// Carries out what a nav key asks: each action is a few lookups in content the store already holds (the
// sidebar's groups, the inbox's groups, the Seats page) and one navigation or one scroll request. Nothing here
// runs per frame; the lists are walked once per key press.

extension Notification.Name {
    /// The open Inbox conversation puts the keyboard in its reply box.
    static let focusInboxReply = Notification.Name("paseo.focusInboxReply")
}

extension AppModel {
    /// The page in the detail column, as the keys read it.
    var navMainPage: NavMainPage {
        switch destination {
        case .agent: .timeline
        case .inbox: inbox.isShown ? .inbox : .other
        case .seats: inbox.isShown ? .seats : .other
        default: .other
        }
    }

    func performNav(_ action: NavAction) {
        let keys = keyboard
        switch action {
        case .openInbox:
            guard inbox.isShown else { return }
            openInbox()
            keys.pane = .main
            if keys.inboxRow == nil { keys.inboxRow = defaultInboxRow() }
        case .openSeats:
            guard inbox.isShown else { return }
            openSeats()
            keys.pane = .main
            if keys.seatRow == nil { keys.seatRow = seatsPage.cards.first?.id }
        case .move(let delta):
            moveHighlight(by: delta)
        case .scroll(let move):
            shownTimeline?.scrolls.request(move)
        case .first, .last:
            let last = action == .last
            switch navMainPage {
            case .timeline:
                if last { shownTimeline?.bottom.request() } else { shownTimeline?.scrolls.request(.top) }
            case .inbox:
                let rows = navInboxRows
                keys.inboxRow = last ? rows.last : rows.first
            case .seats:
                let rows = seatsPage.cards.map(\.id)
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
            } else if navMainPage == .inbox, keys.inboxRow == nil {
                keys.inboxRow = defaultInboxRow()
            } else if navMainPage == .seats, keys.seatRow == nil {
                keys.seatRow = seatsPage.cards.first?.id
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
            case .inbox: if case .conversation = inbox.selection { NotificationCenter.default.post(name: .focusInboxReply, object: nil) }
            default: break
            }
        case .showShortcuts:
            NotificationCenter.default.post(name: .showShortcuts, object: nil)
        case .leaveText:
            // The key monitor leaves the field; the pane that takes the keys is the page in front.
            keys.pane = .main
        }
    }

    // MARK: The lists

    /// The sidebar's rows as j and k walk them. The collapsed groups are the sidebar's own remembered set.
    var navSidebarRows: [NavSidebarRow] {
        let content = sidebar
        let collapsed = Set(AppDefaults.store.stringArray(forKey: "sidebar.collapsed") ?? [])
        return KeyboardNavigation.sidebarRows(groups: content.groups, collapsed: collapsed, searching: !search.isEmpty,
                                              expandedSessionRows: expandedSessionRows,
                                              workspaceSessions: content.workspaceSessions) { serverId, agent in
            navIsSelected(serverId: serverId, agent: agent)
        }
    }

    var navInboxRows: [String] { KeyboardNavigation.inboxRows(inboxGroups, showClosed: inbox.showClosed) }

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
        case .seats: keys.seatRow = NavKeys.moved(from: keys.seatRow, in: seatsPage.cards.map(\.id), by: delta)
        case .timeline, .other: break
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
            guard let id = keys.inboxRow else { return }
            let groups = inboxGroups
            if id.hasPrefix("c:") {
                let conversation = String(id.dropFirst(2))
                Task { await inbox.select(conversation, client: inboxClient()) }
            } else if id.hasPrefix("p:"), let prompt = groups.prompts.first(where: { "p:" + $0.id == id }) {
                open(prompt.ref)
                revealDetail += 1
            } else if id.hasPrefix("d:"), let discussion = groups.discussions.first(where: { "d:" + $0.id == id }) {
                open(discussion.ref)
                revealDetail += 1
            }
        case .seats:
            guard let card = seatsPage.cards.first(where: { $0.id == keys.seatRow }) else { return }
            openSeatSession(card)
        case .timeline, .other:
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
