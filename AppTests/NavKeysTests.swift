import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The single-key navigation's key table, read as a table without a window, and what its actions do to the store.
@MainActor @Suite struct NavKeysTests {
    static func key(_ characters: String, code: UInt16 = 0, shift: Bool = false, control: Bool = false,
                    option: Bool = false, command: Bool = false) -> NavKeyPress {
        NavKeyPress(characters: characters, keyCode: code, command: command, option: option, control: control, shift: shift)
    }

    static let down = key("\u{F701}", code: NavKeyPress.downKeyCode)
    static let up = key("\u{F700}", code: NavKeyPress.upKeyCode)
    static let enter = key("\r", code: NavKeyPress.returnKeyCode)
    static let escape = key("\u{1b}", code: NavKeyPress.escapeKeyCode)

    /// Every key the table names, with Shift where the key is a capital or `?`.
    static let tab = key("\t", code: NavKeyPress.tabKeyCode)
    static let backTab = key("\u{19}", code: NavKeyPress.tabKeyCode, shift: true)
    static let space = key(" ", code: NavKeyPress.spaceKeyCode)

    static let allKeys: [NavKeyPress] = ["i", "s", "j", "k", "h", "l", "r", "g", ".", "o", "/", "d", "n", "p", "u", "e", "1", "9"]
        .map { key($0) }
        + ["J", "K", "G", "?"].map { key($0, shift: true) }
        + [down, up, enter, escape, tab, backTab, space]
        + ["d", "u", "f", "b"].map { key($0, control: true) }

    struct Row: CustomStringConvertible {
        let key: NavKeyPress
        let pane: NavPane
        let main: NavMainPage
        let expected: NavAction?
        var description: String { "\(key.characters) ctrl=\(key.control) \(pane) \(main) -> \(String(describing: expected))" }
    }

    static func row(_ key: NavKeyPress, _ pane: NavPane, _ main: NavMainPage, _ expected: NavAction?) -> Row {
        Row(key: key, pane: pane, main: main, expected: expected)
    }

    static let table: [Row] = [
        // i, a and s open their pages from anywhere.
        row(key("i"), .sidebar, .timeline, .openInbox),
        row(key("i"), .main, .seats, .openInbox),
        row(key("a"), .sidebar, .timeline, .openArchive),
        row(key("a"), .main, .seats, .openArchive),
        row(key("s"), .main, .inbox, .openSeats),
        row(key("s"), .sidebar, .other, .openSeats),
        // j and k, Down and Up: rows in the sidebar and in the lists, a few lines in a timeline.
        row(key("j"), .sidebar, .timeline, .move(1)),
        row(key("k"), .sidebar, .inbox, .move(-1)),
        row(down, .sidebar, .other, .move(1)),
        row(up, .sidebar, .other, .move(-1)),
        row(key("j"), .main, .inbox, .move(1)),
        row(key("k"), .main, .seats, .move(-1)),
        row(down, .main, .seats, .move(1)),
        row(key("j"), .main, .timeline, .scroll(.points(NavKeys.lineStep))),
        row(up, .main, .timeline, .scroll(.points(-NavKeys.lineStep))),
        row(key("j"), .main, .other, nil),
        // Enter opens the highlighted row; a timeline has none, so Enter goes on.
        row(enter, .sidebar, .timeline, .activate),
        row(enter, .main, .inbox, .activate),
        row(enter, .main, .seats, .activate),
        row(enter, .main, .timeline, nil),
        // h and l move the keys between the panes.
        row(key("h"), .main, .timeline, .focus(.sidebar)),
        row(key("l"), .sidebar, .inbox, .focus(.main)),
        // J and K, and . to repeat.
        row(key("J", shift: true), .sidebar, .other, .nextAttention(1)),
        row(key("K", shift: true), .main, .timeline, .nextAttention(-1)),
        row(key("."), .main, .inbox, .repeatJump),
        // r: the reply of what is shown, where there is one.
        row(key("r"), .main, .timeline, .reply),
        row(key("r"), .sidebar, .inboxReader, .reply),
        row(key("r"), .main, .inbox, nil),
        row(key("r"), .main, .seats, nil),
        // g and G: the main pane's ends, whichever pane has the keys.
        row(key("g"), .main, .timeline, .first),
        row(key("G", shift: true), .sidebar, .inbox, .last),
        row(key("g"), .main, .other, nil),
        // Ctrl paging: the main pane, a fraction of the view in a timeline, five or ten rows in a list.
        row(key("d", control: true), .main, .timeline, .scroll(.pages(0.5))),
        row(key("u", control: true), .sidebar, .timeline, .scroll(.pages(-0.5))),
        row(key("f", control: true), .main, .timeline, .scroll(.pages(1))),
        row(key("b", control: true), .main, .timeline, .scroll(.pages(-1))),
        row(key("d", control: true), .main, .inbox, .move(NavKeys.halfPageRows)),
        row(key("b", control: true), .main, .seats, .move(-2 * NavKeys.halfPageRows)),
        row(key("f", control: true), .main, .other, nil),
        // ? shows the shortcuts.
        row(key("?", shift: true), .main, .timeline, .showShortcuts),
        // Esc in nav mode is left to the window; Ctrl with any other key, and Shift with the arrows, are not ours.
        row(escape, .main, .timeline, nil),
        row(key("j", control: true), .main, .timeline, nil),
        row(key("d", shift: true, control: true), .main, .timeline, nil),
        row(NavKeyPress(characters: "\u{F701}", keyCode: NavKeyPress.downKeyCode, shift: true), .sidebar, .other, nil),
        // Keys the table does not name go on: a number answers an open card.
        row(key("1"), .main, .inbox, nil),
        row(key(" "), .main, .inbox, nil),
    ]

    @Test func navModeTable() {
        for row in Self.table {
            #expect(NavKeys.action(row.key, mode: .nav, pane: row.pane, main: row.main) == row.expected, "\(row)")
        }
    }

    @Test func textModeTakesOnlyEsc() {
        for key in Self.allKeys {
            for pane in [NavPane.sidebar, .main, .right] {
                for main in [NavMainPage.timeline, .inbox, .inboxReader, .seats, .other] {
                    let expected: NavAction? = key == Self.escape ? .leaveText : nil
                    #expect(NavKeys.action(key, mode: .text, pane: pane, main: main) == expected, "\(key.characters)")
                }
            }
        }
    }

    @Test func commandOrOptionTakesNothing() {
        for base in Self.allKeys {
            for mode in [NavMode.nav, .text] {
                var withCommand = base
                withCommand.command = true
                var withOption = base
                withOption.option = true
                #expect(NavKeys.action(withCommand, mode: mode, pane: .main, main: .timeline) == nil, "⌘\(base.characters)")
                #expect(NavKeys.action(withOption, mode: mode, pane: .sidebar, main: .inbox) == nil, "⌥\(base.characters)")
            }
        }
    }

    @Test func movesStopAtTheEnds() {
        let ids = ["a", "b", "c"]
        #expect(NavKeys.moved(from: nil, in: ids, by: 1) == "a")
        #expect(NavKeys.moved(from: "gone", in: ids, by: -1) == "a")
        #expect(NavKeys.moved(from: "a", in: ids, by: 1) == "b")
        #expect(NavKeys.moved(from: "c", in: ids, by: 1) == "c")
        #expect(NavKeys.moved(from: "b", in: ids, by: -5) == "a")
        #expect(NavKeys.moved(from: "a", in: [], by: 1) == nil)
    }

    // MARK: The store

    static func agent(_ id: String, workspace: String, unread: Bool) throws -> Agent {
        try #require(Agent(["id": .string(id), "workspaceId": .string(workspace), "cwd": .string("/test/" + workspace),
                            "status": "idle", "requiresAttention": .bool(unread), "attentionReason": "completed"]))
    }

    /// Projects A, B and C, one workspace each, in that order; `unread` names the sessions with something new.
    static func model(unread: Set<String>) throws -> (AppModel, HostStore) {
        let host = HostStore(offer: .direct(serverId: "navkeys-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "test", clientId: "test", appVersion: "test")
        for (id, workspace) in [("a", "A"), ("b", "B"), ("b2", "B"), ("c", "C")] {
            host.agents[id] = try agent(id, workspace: workspace, unread: unread.contains(id))
        }
        let model = AppModel(testHosts: [host])
        model.hostFilter = nil; model.grouping = .project; model.sort = .manual
        model.projectAliases = [:]; model.workspaceOrder = [:]; model.projectOrder = ["project:A", "project:B", "project:C"]
        model.search = ""
        model.expandedSessionRows = []
        model.setCollapsedGroups([])
        return (model, host)
    }

    @Test func jWithNoSessionNeedingAttentionDoesNothing() throws {
        let (model, host) = try Self.model(unread: [])
        let shown = AgentRef(serverId: host.id, agentId: "a")
        model.destination = .agent(shown)
        model.performNav(.nextAttention(1))
        #expect(model.destination == .agent(shown))
        model.performNav(.nextAttention(-1))
        model.performNav(.repeatJump)
        #expect(model.destination == .agent(shown))
    }

    @Test func jAndKOpenTheNextSessionWithSomethingNewAndDotRepeats() throws {
        let (model, host) = try Self.model(unread: ["b2", "c"])
        func ref(_ id: String) -> AgentRef { AgentRef(serverId: host.id, agentId: id) }
        model.destination = .agent(ref("a"))
        model.keyboard.pane = .sidebar

        // J from A: B's unread session, and the main pane takes the keys.
        model.performNav(.nextAttention(1))
        #expect(model.destination == .agent(ref("b2")))
        #expect(model.keyboard.pane == .main)
        // . repeats J: C.
        model.performNav(.repeatJump)
        #expect(model.destination == .agent(ref("c")))
        // J past the last wraps to the first.
        model.performNav(.nextAttention(1))
        #expect(model.destination == .agent(ref("b2")))
        // K from B's session: C, wrapping backwards.
        model.performNav(.nextAttention(-1))
        #expect(model.destination == .agent(ref("c")))
        model.performNav(.repeatJump)
        #expect(model.destination == .agent(ref("b2")))
    }

    @Test func aSessionBesideTheShownOneComesNext() {
        let t = { (row: Int, id: String) in (row: row, ref: AgentRef(serverId: "h", agentId: id)) }
        let targets = [t(0, "a"), t(2, "c1"), t(2, "c2"), t(4, "e")]
        // Shown: a session of row 2 with nothing new; J takes its neighbour c1, K the row before.
        let shown = (row: 2, ref: AgentRef(serverId: "h", agentId: "c0"))
        #expect(KeyboardNavigation.nextAttention(targets, current: shown, direction: 1)?.agentId == "c1")
        #expect(KeyboardNavigation.nextAttention(targets, current: shown, direction: -1)?.agentId == "a")
        // Shown: c1 itself.
        #expect(KeyboardNavigation.nextAttention(targets, current: t(2, "c1"), direction: 1)?.agentId == "c2")
        #expect(KeyboardNavigation.nextAttention(targets, current: t(2, "c1"), direction: -1)?.agentId == "a")
        // Nothing shown: J the first, K the last. Only the shown one has something new: nothing.
        #expect(KeyboardNavigation.nextAttention(targets, current: nil, direction: 1)?.agentId == "a")
        #expect(KeyboardNavigation.nextAttention(targets, current: nil, direction: -1)?.agentId == "e")
        #expect(KeyboardNavigation.nextAttention([t(0, "a")], current: t(0, "a"), direction: 1) == nil)
    }

    @Test func sidebarRowsFollowWhatTheSidebarShows() throws {
        let (model, host) = try Self.model(unread: [])
        let groups = model.sidebar.groups
        #expect(groups.map(\.id) == ["project:A", "project:B", "project:C"])
        let b = try #require(groups[1].rows.first)
        let bKey = AppModel.rowKey(serverId: host.id, agent: b.agent)
        let sessions = [host.id + "|B": [try #require(host.agents["b"]), try #require(host.agents["b2"])]]
        func rows(collapsed: Set<String>, expanded: Set<String>, selected: String? = nil) -> [String] {
            KeyboardNavigation.sidebarRows(groups: groups, collapsed: collapsed, searching: false, expandedSessionRows: expanded,
                                           workspaceSessions: sessions) { _, agent in agent.id == selected }.map(\.id)
        }
        let a = "row:" + AppModel.rowKey(serverId: host.id, agent: groups[0].rows[0].agent)
        let c = "row:" + AppModel.rowKey(serverId: host.id, agent: groups[2].rows[0].agent)
        #expect(rows(collapsed: [], expanded: []) == [a, "row:" + bKey, c])
        // An expanded workspace row's sessions follow it.
        #expect(rows(collapsed: [], expanded: [bKey]) == [a, "row:" + bKey, "child:\(host.id)|b", "child:\(host.id)|b2", c])
        // A collapsed group keeps only the row being viewed.
        #expect(rows(collapsed: ["project:B"], expanded: []) == [a, c])
        #expect(rows(collapsed: ["project:B", "project:C"], expanded: [], selected: b.agent.id) == [a, "row:" + bKey])

        // j from nothing starts at the top; h takes the sidebar at the session shown; Enter opens it.
        model.keyboard.pane = .sidebar
        model.performNav(.move(1))
        #expect(model.keyboard.sidebarRow?.id == a)
        model.destination = .agent(AgentRef(serverId: host.id, agentId: "c"))
        model.performNav(.focus(.sidebar))
        #expect(model.keyboard.sidebarRow?.id == c)
        model.performNav(.move(-1))
        model.performNav(.activate)
        #expect(model.destination == .agent(b.ref))
        #expect(model.keyboard.pane == .main)
    }

    /// The sidebar's collapsed groups have one owner: a group the sidebar collapses is what j and k skip, and a new
    /// store reads the same set from what the last one stored.
    @Test func collapsedGroupsHaveOneOwnerThatSurvivesANewStore() throws {
        let (model, host) = try Self.model(unread: [])
        let groups = model.sidebar.groups
        let row = { (group: Int) in "row:" + AppModel.rowKey(serverId: host.id, agent: groups[group].rows[0].agent) }
        #expect(model.navSidebarRows.map(\.id) == [row(0), row(1), row(2)])

        // A header's tap and its menu go through these.
        model.toggleGroupCollapsed("project:B")
        #expect(model.collapsedGroups == ["project:B"])
        #expect(model.navSidebarRows.map(\.id) == [row(0), row(2)])
        model.setCollapsedGroups(["project:A", "project:B"])
        #expect(model.navSidebarRows.map(\.id) == [row(2)])
        // The unread count's button opens its group.
        model.expandGroup("project:A")
        model.expandGroup("project:C")
        #expect(model.collapsedGroups == ["project:B"])

        // The next launch's store starts with the same set and the same rows.
        let next = AppModel(testHosts: [host])
        next.hostFilter = nil; next.grouping = .project; next.sort = .manual; next.search = ""
        #expect(next.collapsedGroups == ["project:B"])
        #expect(next.navSidebarRows.map(\.id) == [row(0), row(2)])
        next.toggleGroupCollapsed("project:B")
        #expect(AppModel(testHosts: [host]).collapsedGroups.isEmpty)
    }

    @Test func listsDrawTheirHighlightOnlyWhereTheKeysAre() {
        let keys = KeyboardNavigation()
        keys.inboxRow = "c:1"
        keys.seatRow = "Engine"
        keys.pane = .main
        #expect(keys.highlighted(.inbox, page: .inbox) == "c:1")
        #expect(keys.highlighted(.inbox, page: .seats) == nil)
        #expect(keys.highlighted(.seats, page: .seats) == "Engine")
        #expect(keys.highlighted(.sidebar, page: .inbox) == nil)
        keys.pane = .sidebar
        #expect(keys.highlighted(.inbox, page: .inbox) == nil)
    }

    @Test func inboxRowsInTheIndexsOrder() throws {
        func conversation(_ id: String, _ state: String) throws -> InboxConversation {
            try #require(InboxConversation(try JSONValue.parse(#"{"id":"\#(id)","kind":"mail","subject":"s","seat":"Engine","state":"\#(state)"}"#)))
        }
        var groups = InboxGroups()
        groups.waitingOnYou = [try conversation("w1", "waiting_on_you")]
        groups.withCoFounder = [try conversation("h1", "waiting_on_you")]
        groups.archive = [try conversation("x1", "closed"), try conversation("s1", "waiting_on_seat")]
        #expect(InboxIndex.make(groups, done: false, filter: "").ids == ["c:w1", "c:h1"])
        #expect(InboxIndex.make(groups, done: true, filter: "").ids == ["c:x1", "c:s1"])
    }
}

private extension SessionGroup.Row {
    var ref: AgentRef { AgentRef(serverId: serverId, agentId: agent.id) }
}
