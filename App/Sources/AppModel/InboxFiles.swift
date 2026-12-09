import Foundation
import Observation

/// The panel beside the inbox on the Mac: two fixed tabs, Files and Docs, that show trees of the seats' directory,
/// then one tab per file opened from a message or a tree, newest last. A file keeps the host it was resolved on, so
/// a tab reads the same file if the inbox moves to another host. The trees and the tab in front outlive the panel's
/// closing, for the app's run.
@MainActor @Observable
final class InboxFiles {
    struct Tab: Hashable, Identifiable {
        let serverId: String
        /// Absolute on that host.
        let path: String

        var id: String { serverId + "\u{0}" + path }
        var name: String { (path as NSString).lastPathComponent }
    }

    /// The two fixed tabs.
    enum Tree: Equatable {
        case files, docs
    }

    /// The tab in front: a tree or a file.
    enum Front: Equatable {
        case tree(Tree)
        case file(Tab)
    }

    /// The most tabs kept; opening another closes the oldest.
    static let maximumTabs = 12

    private(set) var tabs: [Tab] = []
    /// The tab in front, kept while the panel is closed: the panel opens on it. Docs the first time.
    private(set) var front: Front = .tree(.docs)
    /// The tree shown last, which comes to the front when the last file tab closes.
    private(set) var lastTree: Tree = .docs
    private(set) var isOpen = false
    /// The line each tab was last opened at, from links like `Foo.swift:42`.
    private(set) var lines: [Tab: Int] = [:]
    /// Counts openings, so a file opened again at the same line scrolls back to it.
    private(set) var opens = 0

    let filesTree = FileTree(kind: .files)
    let docsTree = FileTree(kind: .docs)

    /// The file tab in front, if a file is in front.
    var selected: Tab? {
        if case .file(let tab) = front { tab } else { nil }
    }

    func tree(_ tree: Tree) -> FileTree {
        switch tree {
        case .files: filesTree
        case .docs: docsTree
        }
    }

    /// Opens the panel, or closes it. It opens on the tab that was in front.
    func toggle() {
        isOpen.toggle()
    }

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
        front = .file(tab)
        isOpen = true
        opens += 1
    }

    func select(_ tab: Tab) {
        guard tabs.contains(tab), front != .file(tab) else { return }
        front = .file(tab)
    }

    /// Brings a tree to the front, as it was left.
    func show(_ tree: Tree) {
        if front != .tree(tree) { front = .tree(tree) }
        if lastTree != tree { lastTree = tree }
    }

    /// Closes a file tab; the one after it comes to the front, else the one before, else the tree shown last.
    func close(_ tab: Tab) {
        guard let index = tabs.firstIndex(of: tab) else { return }
        tabs.remove(at: index)
        lines[tab] = nil
        guard front == .file(tab) else { return }
        front = tabs.isEmpty ? .tree(lastTree) : .file(tabs[min(index, tabs.count - 1)])
    }

    /// Closes every file tab and the panel; the trees stay as they were.
    func closeAll() {
        tabs = []
        lines = [:]
        front = .tree(lastTree)
        isOpen = false
    }
}
