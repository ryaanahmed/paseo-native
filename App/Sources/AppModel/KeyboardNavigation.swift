import Foundation
import Observation
import PaseoKit

// Single-key navigation on the Mac. Outside a text field the window is in nav mode: single keys move through
// the app (i Inbox, s Seats, j/k rows, J/K the next session with something new). In a text field, a sheet, a
// popover or a control that takes the arrow keys it is in text mode, and every key goes where it went before.
// `NavKeys.action` decides what a key does from the mode, the focused pane and the page in front; the store
// below holds the focused pane and each list's highlighted row; `AppModel.performNav` carries an action out.

/// Where nav mode's keys go: the sidebar's session list, or the page in the detail column.
enum NavPane: Equatable {
    case sidebar, main
}

/// Whether a key may be a nav key: in a text field (or anything else that owns input) it never is.
enum NavMode: Equatable {
    case nav, text
}

/// The page in the detail column, as far as the keys care.
enum NavMainPage: Equatable {
    case timeline, inbox, seats, other
}

/// The lists that draw a highlighted row.
enum NavList: String {
    case sidebar, inbox, seats
}

/// One key press as the key table reads it.
struct NavKeyPress: Equatable {
    /// The characters with Shift applied and every other modifier ignored: "J" for Shift+J, "d" for Ctrl+D.
    var characters: String
    var keyCode: UInt16 = 0
    var command = false
    var option = false
    var control = false
    var shift = false

    static let escapeKeyCode: UInt16 = 53
    static let returnKeyCode: UInt16 = 36
    static let enterKeyCode: UInt16 = 76
    static let downKeyCode: UInt16 = 125
    static let upKeyCode: UInt16 = 126
}

/// What a key does in nav mode.
enum NavAction: Equatable {
    case openInbox
    case openSeats
    /// Moves the focused list's highlight by this many rows.
    case move(Int)
    /// Scrolls the session's timeline.
    case scroll(TimelineKeyScrolls.Move)
    /// The top and the bottom of the main pane: its first and last row, or the timeline's top and newest message.
    case first
    case last
    /// Opens the highlighted row, as a click on it does.
    case activate
    case focus(NavPane)
    /// Opens the next (+1) or previous (-1) session in the sidebar that has something new for him.
    case nextAttention(Int)
    /// The last `nextAttention` again.
    case repeatJump
    /// Puts the keyboard in the reply of what is shown: the session's composer or the open card's reply box.
    case reply
    case showShortcuts
    /// Esc in a text field: leave it for nav mode, once the field has done what its own Esc does.
    case leaveText
}

enum NavKeys {
    /// How far j and k scroll a session's timeline: about three lines of text.
    static let lineStep: CGFloat = 60
    /// How many rows Ctrl+D and Ctrl+U move in a list; Ctrl+F and Ctrl+B move twice as many.
    static let halfPageRows = 5

    /// The key table. Nil leaves the key to whatever had it before: everything in text mode but Esc, anything with
    /// ⌘ or ⌥ held, and Ctrl with anything but D, U, F and B.
    static func action(_ key: NavKeyPress, mode: NavMode, pane: NavPane, main: NavMainPage) -> NavAction? {
        if key.command || key.option { return nil }
        if mode == .text {
            return key.keyCode == NavKeyPress.escapeKeyCode && !key.control && !key.shift ? .leaveText : nil
        }
        let lists = main == .inbox || main == .seats

        // Paging in the main pane, the only keys taken with Ctrl held.
        if key.control {
            if key.shift { return nil }
            let pages: CGFloat
            switch key.characters {
            case "d": pages = 0.5
            case "u": pages = -0.5
            case "f": pages = 1
            case "b": pages = -1
            default: return nil
            }
            if main == .timeline { return .scroll(.pages(pages)) }
            if lists { return .move(Int(pages * 2) * halfPageRows) }
            return nil
        }

        // Keys named by their code, where the characters are a control or function character.
        switch key.keyCode {
        case NavKeyPress.downKeyCode, NavKeyPress.upKeyCode:
            if key.shift { return nil }
            return row(key.keyCode == NavKeyPress.downKeyCode ? 1 : -1, pane: pane, main: main)
        case NavKeyPress.returnKeyCode, NavKeyPress.enterKeyCode:
            if key.shift { return nil }
            return pane == .sidebar || lists ? .activate : nil
        case NavKeyPress.escapeKeyCode:
            return nil
        default:
            break
        }

        switch key.characters {
        case "i": return .openInbox
        case "s": return .openSeats
        case "j": return row(1, pane: pane, main: main)
        case "k": return row(-1, pane: pane, main: main)
        case "h": return .focus(.sidebar)
        case "l": return .focus(.main)
        case "J": return .nextAttention(1)
        case "K": return .nextAttention(-1)
        case ".": return .repeatJump
        case "r": return main == .timeline || main == .inbox ? .reply : nil
        case "g": return main == .other ? nil : .first
        case "G": return main == .other ? nil : .last
        case "?": return .showShortcuts
        default: return nil
        }
    }

    /// j and k, Down and Up: a row in the sidebar or a list, a few lines in a timeline.
    private static func row(_ delta: Int, pane: NavPane, main: NavMainPage) -> NavAction? {
        if pane == .sidebar { return .move(delta) }
        switch main {
        case .inbox, .seats: return .move(delta)
        case .timeline: return .scroll(.points(CGFloat(delta) * lineStep))
        case .other: return nil
        }
    }

    /// Whether the Inbox's focus is on a control that owns the keys: a button, a pop-up or the checkbox. The text
    /// boxes are text views, which the window's own test finds; the message pane takes only number keys.
    static func controlHoldsKeys(_ focus: InboxFocus?) -> Bool {
        switch focus {
        case nil, .messages, .text, .subject: false
        case .to, .send, .delivery, .closeAfterSending, .discuss, .done, .option: true
        }
    }

    /// The highlight moved by `delta` rows within `ids`, stopping at either end. With no highlight, or one no
    /// longer listed, a move starts at the first row.
    static func moved(from current: String?, in ids: [String], by delta: Int) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else { return ids[0] }
        return ids[min(max(index + delta, 0), ids.count - 1)]
    }
}

/// One session row of the sidebar as j and k walk it: a workspace's row, or one of its sessions while the row is
/// expanded.
struct NavSidebarRow: Equatable {
    /// The highlight's identity: "row:" and the row key for a workspace's row, "child:" and "serverId|agentId" for
    /// a session under it.
    let id: String
    let ref: AgentRef
    let groupId: String
    /// The row's place in its group; a session under a row carries the row's place.
    let indexInGroup: Int
    let isChild: Bool
}

/// The timeline in front, as the keys reach it: the session view registers its own while it is on screen.
struct TimelineKeyTarget {
    let scrolls: TimelineKeyScrolls
    let bottom: ScrollToBottomRequests
}

/// The keyboard's place in the window: the focused pane and the highlighted row of each list. Marks read the
/// pane and their own list's highlight; nothing else draws from it.
@Observable @MainActor final class KeyboardNavigation {
    var pane = NavPane.main
    var sidebarRow: NavSidebarRow?
    var inboxRow: String?
    var seatRow: String?

    /// The direction of the last J or K, for `.`.
    @ObservationIgnored var lastJump: Int?
    /// A control in the Inbox has the keyboard (a pop-up, a button or the checkbox it reached with Tab): the
    /// window is in text mode until Esc or a click elsewhere.
    @ObservationIgnored var controlHoldsKeys = false
    @ObservationIgnored private var timelines: [AgentRef: TimelineKeyTarget] = [:]

    /// A session view came on screen; it takes the keys for its session.
    func showTimeline(_ ref: AgentRef, _ target: TimelineKeyTarget) {
        timelines[ref] = target
    }

    /// A session view went away; another view of the same session may have taken its place.
    func hideTimeline(_ ref: AgentRef, scrolls: TimelineKeyScrolls) {
        if timelines[ref]?.scrolls === scrolls { timelines[ref] = nil }
    }

    func timeline(_ ref: AgentRef) -> TimelineKeyTarget? { timelines[ref] }

    /// The row a list draws as highlighted: only the focused pane's list shows one.
    func highlighted(_ list: NavList, page: NavMainPage) -> String? {
        switch list {
        case .sidebar: pane == .sidebar ? sidebarRow?.id : nil
        case .inbox: pane == .main && page == .inbox ? inboxRow : nil
        case .seats: pane == .main && page == .seats ? seatRow : nil
        }
    }

    /// The id a highlighted row carries for its list's scroll view.
    static func scrollID(_ list: NavList, _ id: String) -> String { "nav-" + list.rawValue + "-" + id }

    // MARK: The lists

    /// The sidebar's session rows in the order it draws them. A collapsed group contributes only the row being
    /// viewed, as the sidebar shows it; rows past a group's first eight are included, and the sidebar shows them
    /// when the highlight reaches one. A workspace row's sessions follow it while the row is expanded.
    static func sidebarRows(groups: [SessionGroup], collapsed: Set<String>, searching: Bool,
                            expandedSessionRows: Set<String>, workspaceSessions: [String: [Agent]],
                            isSelected: (String, Agent) -> Bool) -> [NavSidebarRow] {
        var result: [NavSidebarRow] = []
        for group in groups {
            let isCollapsed = collapsed.contains(group.id) && !searching
            for (index, row) in group.rows.enumerated() {
                if isCollapsed && !isSelected(row.serverId, row.agent) { continue }
                let key = AppModel.rowKey(serverId: row.serverId, agent: row.agent)
                result.append(NavSidebarRow(id: "row:" + key, ref: AgentRef(serverId: row.serverId, agentId: row.agent.id),
                                            groupId: group.id, indexInGroup: index, isChild: false))
                let children = row.agent.workspaceId.flatMap { workspaceSessions[row.serverId + "|" + $0] } ?? []
                guard children.count > 1, expandedSessionRows.contains(key) else { continue }
                for child in children {
                    let childKey = row.serverId + "|" + child.id
                    result.append(NavSidebarRow(id: "child:" + childKey, ref: AgentRef(serverId: row.serverId, agentId: child.id),
                                                groupId: group.id, indexInGroup: index, isChild: true))
                }
            }
        }
        return result
    }

    /// The Inbox list's rows in the order it draws them: waiting on him, his sessions' questions, waiting on seats,
    /// discussions, and the closed ones while they are shown.
    static func inboxRows(_ groups: InboxGroups, showClosed: Bool) -> [String] {
        var ids = groups.waitingOnYou.map { "c:" + $0.id }
        ids += groups.prompts.map { "p:" + $0.id }
        ids += groups.waitingOnSeats.map { "c:" + $0.id }
        ids += groups.discussions.map { "d:" + $0.id }
        if showClosed { ids += groups.closed.map { "c:" + $0.id } }
        return ids
    }

    /// The sessions with something new for him, in sidebar order: each group's rows in turn, and each row's unread
    /// sessions as the sidebar's own unread count lists them. Collapsed groups count, as their headers' counts do.
    static func attentionTargets(groups: [SessionGroup], unread: [String: [AgentRef]]) -> [(row: Int, ref: AgentRef)] {
        var result: [(row: Int, ref: AgentRef)] = []
        var row = 0
        for group in groups {
            for r in group.rows {
                for ref in unread[AppModel.rowKey(serverId: r.serverId, agent: r.agent)] ?? [] { result.append((row, ref)) }
                row += 1
            }
        }
        return result
    }

    /// The next (+1) or previous (-1) target after the session shown, wrapping around; nil when no other session
    /// has something new. `current` is the shown session and its row in the sidebar; nil when no session is shown.
    static func nextAttention(_ targets: [(row: Int, ref: AgentRef)], current: (row: Int, ref: AgentRef)?,
                              direction: Int) -> AgentRef? {
        // Where the shown session sorts among the targets: at its own place when it is one, else just before its
        // row's targets, so a session beside it in the same workspace comes next.
        let place: Double
        if let current, let own = targets.firstIndex(where: { $0.ref == current.ref }) {
            place = Double(own)
        } else if let current {
            place = Double(targets.firstIndex { $0.row >= current.row } ?? targets.count) - 0.5
        } else {
            place = direction > 0 ? -0.5 : Double(targets.count) - 0.5
        }
        let others = targets.enumerated().filter { $0.element.ref != current?.ref }
        let next = direction > 0
            ? others.first { Double($0.offset) > place } ?? others.first
            : others.last { Double($0.offset) < place } ?? others.last
        return next?.element.ref
    }
}
