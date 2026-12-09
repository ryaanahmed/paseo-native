import Foundation
import PaseoKit

// The file trees outside a workspace's Files tab: the inbox panel's Files and Docs tabs, rooted at the seats'
// directory, and the explorer's Docs tab, rooted at its workspace's directory. Each tree reads its top level when it
// first shows and again on its refresh control; nothing polls.

extension AppModel {
    /// The directory the inbox's trees show: the session directory of the first seat, in the inbox's seat order,
    /// whose session the inbox's host knows. Nil while no seat's session is known there.
    func inboxTreeSource() -> FileTree.Source? {
        guard let host = inboxHost else { return nil }
        let directory = inbox.list.seats.lazy
            .compactMap { seat in seat.agentId.flatMap { host.agents[$0]?.cwd } }
            .first { !$0.isEmpty }
        guard let directory else { return nil }
        return .on(host, directory: directory)
    }

    /// The inbox's button and its key: opens the panel on the tab that was in front, or closes it.
    func toggleInboxFilePanel() {
        inbox.files.toggle()
        if inbox.files.isOpen, case .tree(let tree) = inbox.files.front { showInboxTree(tree) }
    }

    /// Brings a tree to the front of the inbox's panel and reads it the first time it shows. Without a seat's
    /// directory the tree stays empty and says so; the next showing tries again.
    func showInboxTree(_ tree: InboxFiles.Tree) {
        inbox.files.show(tree)
        let store = inbox.files.tree(tree)
        if let source = inboxTreeSource() { store.use(source) }
        store.start()
    }

    /// The tree's refresh control: the seats' directory is looked up again, then the tree read again.
    func refreshInboxTree(_ tree: InboxFiles.Tree) {
        let store = inbox.files.tree(tree)
        if let source = inboxTreeSource() { store.use(source) }
        store.start()
        store.refresh()
    }

    /// A file chosen in one of the inbox's trees opens as a tab of the panel.
    func openInboxTreeFile(_ path: String, from tree: InboxFiles.Tree) {
        guard let serverId = inbox.files.tree(tree).serverId else { return }
        inbox.files.open(path, line: nil, serverId: serverId)
    }

    /// The explorer's Docs tree for a workspace, made the first time it is asked for. Making one changes nothing a
    /// view observes.
    func workspaceDocsTree(_ ref: WorkspaceRef) -> FileTree {
        if let tree = workspaceDocsTrees[ref] { return tree }
        let tree = FileTree(kind: .docs)
        workspaceDocsTrees[ref] = tree
        return tree
    }

    /// The explorer's Docs tab came on screen: its tree is rooted at the workspace's directory and read once.
    func showWorkspaceDocs(_ ref: WorkspaceRef, host: HostStore, directory: String) {
        let tree = workspaceDocsTree(ref)
        tree.use(.on(host, directory: directory))
        tree.start()
    }
}
