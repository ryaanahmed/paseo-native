import Foundation
import Observation

/// The files opened from inbox messages, shown in the panel beside the inbox on the Mac: one tab per file, newest
/// last, and the tab in front. A file keeps the host it was resolved on, so a tab reads the same file if the inbox
/// moves to another host.
@MainActor @Observable
final class InboxFiles {
    struct Tab: Hashable, Identifiable {
        let serverId: String
        /// Absolute on that host.
        let path: String

        var id: String { serverId + "\u{0}" + path }
        var name: String { (path as NSString).lastPathComponent }
    }

    /// The most tabs kept; opening another closes the oldest.
    static let maximumTabs = 12

    private(set) var tabs: [Tab] = []
    private(set) var selected: Tab?
    /// The line each tab was last opened at, from links like `Foo.swift:42`.
    private(set) var lines: [Tab: Int] = [:]
    /// Counts openings, so a file opened again at the same line scrolls back to it.
    private(set) var opens = 0

    var isOpen: Bool { selected != nil }

    /// Shows a file in front, in its own tab: a new tab after the others, or the one already open.
    func open(_ path: String, line: Int?, serverId: String) {
        let tab = Tab(serverId: serverId, path: path)
        if !tabs.contains(tab) {
            if tabs.count >= Self.maximumTabs {
                let oldest = tabs.removeFirst()
                lines[oldest] = nil
            }
            tabs.append(tab)
        }
        lines[tab] = line
        selected = tab
        opens += 1
    }

    func select(_ tab: Tab) {
        guard tabs.contains(tab), selected != tab else { return }
        selected = tab
    }

    /// Closes a tab; the one after it comes to the front, else the one before. The last closes the panel.
    func close(_ tab: Tab) {
        guard let index = tabs.firstIndex(of: tab) else { return }
        tabs.remove(at: index)
        lines[tab] = nil
        guard selected == tab else { return }
        selected = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)]
    }

    func closeAll() {
        tabs = []
        lines = [:]
        selected = nil
    }
}
