import Foundation
import Observation
import PaseoKit

// Single-key navigation on the Mac. Outside a text field the window is in nav mode: single keys move through
// the app (i Inbox, s Seats, j/k rows, J/K the next session with something new, Tab the next pane). In a text
// field, a sheet, a popover or a control that takes the arrow keys it is in text mode, and every key goes where it
// went before. The Inbox is one pane that shows its index or one conversation, the reader, each with its own keys:
// in the reader j and k open the next and previous conversation, and i from anywhere shows the index.
// `NavKeys.action` decides what a key does from the mode, the focused pane and the page in front; the store
// below holds the focused pane and each list's highlighted row; `AppModel.performNav` carries an action out.

/// Where nav mode's keys go: the sidebar's session list, or the page in the detail column. The right pane (changes
/// and files) takes the keys only as its own list: while it has them the window is in text mode.
enum NavPane: Equatable {
    case sidebar, main, right
}

/// Whether a key may be a nav key: in a text field (or anything else that owns input) it never is.
enum NavMode: Equatable {
    case nav, text
}

/// The page in the detail column, as far as the keys care. `inbox` is the Inbox's index; `inboxReader` is the
/// Inbox showing one conversation, or the new message form, in place of the index.
enum NavMainPage: Equatable {
    case timeline, inbox, inboxReader, seats, other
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
    static let tabKeyCode: UInt16 = 48
    static let spaceKeyCode: UInt16 = 49
    static let downKeyCode: UInt16 = 125
    static let upKeyCode: UInt16 = 126
}

/// What a key does in nav mode.
enum NavAction: Equatable {
    /// i: the index on the Inbox list, from any page, the reader included, whichever list was showing.
    case openInbox
    /// a: the index on the Archive list, from any page, the reader included.
    case openArchive
    case openSeats
    /// Moves the focused list's highlight by this many rows.
    case move(Int)
    /// Scrolls the session's timeline, or the reader.
    case scroll(TimelineKeyScrolls.Move)
    /// The top and the bottom of the main pane: a list's first and last row, or the top and the newest message of
    /// a timeline or the reader.
    case first
    case last
    /// Opens the highlighted row, as a click on it does.
    case activate
    case focus(NavPane)
    /// Tab (+1) and Shift+Tab (-1): the next or previous pane that is shown.
    case cyclePane(Int)
    /// `/` in the index: the keyboard goes to the filter.
    case filterIndex
    /// Switches the index between the open conversations and Done.
    case toggleDone
    /// j and k in the reader: the next or previous conversation in the index's order.
    case nextConversation(Int)
    /// u in the reader: back to the index, with the conversation highlighted.
    case backToIndex
    /// A number in the reader: answers the open card's option at once.
    case answer(Int)
    /// e in the reader: closes the conversation and returns to the index.
    case archive
    /// f in the Inbox, its index or its reader: opens or closes the file panel beside it.
    case toggleFilePanel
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
    /// How far j and k scroll a session's timeline, and the arrows the reader: about three lines of text.
    static let lineStep: CGFloat = 60
    /// How many rows Ctrl+D and Ctrl+U move in a list; Ctrl+F and Ctrl+B move twice as many.
    static let halfPageRows = 5
    /// How far Space pages the reader: most of its height, so the line read last stays in view.
    static let readerPage: CGFloat = 0.9

    /// The key table. Nil leaves the key to whatever had it before: everything in text mode but Esc, anything with
    /// ⌘ or ⌥ held, and Ctrl with anything but D, U, F and B.
    static func action(_ key: NavKeyPress, mode: NavMode, pane: NavPane, main: NavMainPage) -> NavAction? {
        if key.command || key.option { return nil }
        if mode == .text {
            return key.keyCode == NavKeyPress.escapeKeyCode && !key.control && !key.shift ? .leaveText : nil
        }
        let lists = main == .inbox || main == .seats
        // The reader's own keys answer only while the main pane has the keys.
        let reader = main == .inboxReader && pane == .main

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
            if main == .timeline || main == .inboxReader { return .scroll(.pages(pages)) }
            if lists { return .move(Int(pages * 2) * halfPageRows) }
            return nil
        }

        // Keys named by their code, where the characters are a control or function character.
        switch key.keyCode {
        case NavKeyPress.tabKeyCode:
            return .cyclePane(key.shift ? -1 : 1)
        case NavKeyPress.spaceKeyCode:
            return reader ? .scroll(.pages(key.shift ? -readerPage : readerPage)) : nil
        case NavKeyPress.downKeyCode, NavKeyPress.upKeyCode:
            if key.shift { return nil }
            let delta = key.keyCode == NavKeyPress.downKeyCode ? 1 : -1
            // The reader's arrows scroll it by lines, as j and k scroll a session's timeline.
            if reader { return .scroll(.points(CGFloat(delta) * lineStep)) }
            return row(delta, pane: pane, main: main)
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
        case "a": return .openArchive
        case "s": return .openSeats
        case "j": return reader ? .nextConversation(1) : row(1, pane: pane, main: main)
        case "k": return reader ? .nextConversation(-1) : row(-1, pane: pane, main: main)
        case "h": return .focus(.sidebar)
        case "l": return .focus(.main)
        case "J": return .nextAttention(1)
        case "K": return .nextAttention(-1)
        case ".": return .repeatJump
        case "r": return main == .timeline || main == .inboxReader ? .reply : nil
        case "g": return main == .other ? nil : .first
        case "G": return main == .other ? nil : .last
        case "?": return .showShortcuts
        default: break
        }

        // The Inbox's index and its reader.
        if main == .inbox {
            switch key.characters {
            case "o": return pane == .main ? .activate : nil
            case "/": return .filterIndex
            case "d": return .toggleDone
            case "f": return .toggleFilePanel
            default: return nil
            }
        }
        if main == .inboxReader {
            switch key.characters {
            case "u": return .backToIndex
            case "e": return reader ? .archive : nil
            case "f": return .toggleFilePanel
            case "1", "2", "3", "4", "5", "6", "7", "8", "9": return reader ? .answer(Int(key.characters)!) : nil
            default: return nil
            }
        }
        return nil
    }

    /// j and k, Down and Up, outside the reader: a row in the sidebar or a list, a few lines in a timeline.
    private static func row(_ delta: Int, pane: NavPane, main: NavMainPage) -> NavAction? {
        if pane == .sidebar { return .move(delta) }
        switch main {
        case .inbox, .seats: return .move(delta)
        case .inboxReader: return nil
        case .timeline: return .scroll(.points(CGFloat(delta) * lineStep))
        case .other: return nil
        }
    }

    /// Whether the Inbox's focus is on a control that owns the keys: a button or the To pop-up. The text
    /// boxes are text views, which the window's own test finds; the message pane takes only number keys.
    static func controlHoldsKeys(_ focus: InboxFocus?) -> Bool {
        switch focus {
        case nil, .text, .subject: false
        case .to, .send, .done, .option: true
        }
    }

    /// The highlight moved by `delta` rows within `ids`, stopping at either end. With no highlight, or one no
    /// longer listed, a move starts at the first row.
    static func moved(from current: String?, in ids: [String], by delta: Int) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else { return ids[0] }
        return ids[min(max(index + delta, 0), ids.count - 1)]
    }

    /// The pane Tab (+1) or Shift+Tab (-1) moves to among those shown, wrapping around. A pane that is not shown
    /// counts as the main pane.
    static func nextPane(from current: NavPane, shown: [NavPane], direction: Int) -> NavPane {
        guard !shown.isEmpty else { return current }
        let at = shown.firstIndex(of: current) ?? shown.firstIndex(of: .main) ?? 0
        let n = shown.count
        return shown[((at + direction) % n + n) % n]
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

    /// The conversations j and k walk in the reader: the index's conversations as it listed them when the reader opened, so a
    /// conversation he answers keeps its place while he works down the list.
    @ObservationIgnored var readerOrder: [String] = []
    /// The reader on screen takes Space and the paging keys.
    @ObservationIgnored private(set) var readerScrolls: TimelineKeyScrolls?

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

    /// The Inbox's reader came on screen, or went away; a later reader may have taken its place.
    func showReader(_ scrolls: TimelineKeyScrolls) { readerScrolls = scrolls }

    func hideReader(_ scrolls: TimelineKeyScrolls) {
        if readerScrolls === scrolls { readerScrolls = nil }
    }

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
