#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

struct NoSuchDirectory: Error { let path: String }

/// A host's directories, by path relative to the tree's directory, and every listing asked of them.
@MainActor final class FakeDirectories {
    var entries: [String: [FileEntry]]
    private(set) var listed: [String] = []

    init(_ entries: [String: [FileEntry]]) {
        self.entries = entries
    }

    static func entry(_ path: String, directory: Bool = false) -> FileEntry {
        FileEntry(["name": .string((path as NSString).lastPathComponent), "path": .string(path),
                   "kind": .string(directory ? "directory" : "file")])!
    }

    static func directory(_ path: String) -> FileEntry { entry(path, directory: true) }

    func source(serverId: String = "h", directory: String = "/w", branches: [String: String] = [:]) -> FileTree.Source {
        FileTree.Source(serverId: serverId, directory: directory, order: FileTreeOrder(),
                        list: { [self] path in
                            listed.append(path)
                            guard let found = entries[path] else { throw NoSuchDirectory(path: path) }
                            return found
                        },
                        branch: { branches[$0] })
    }

    /// A workspace directory with checkouts at its top and under `worktrees`, and directories that are not
    /// checkouts beside them.
    static func workspace() -> FakeDirectories {
        FakeDirectories([
            ".": [directory("notes"), directory("app"), entry("README.md"), directory("worktrees"), directory("lib"),
                  directory(".git")],
            "app": [directory("app/src"), directory("app/docs")],
            "app/docs": [entry("app/docs/index.md"), directory("app/docs/plans"), entry("app/docs/.draft.md"),
                         directory("app/docs/issues")],
            "app/docs/plans": [entry("app/docs/plans/one.md")],
            "app/docs/issues": [],
            "lib": [directory("lib/docs")],
            "lib/docs": [entry("lib/docs/api.md")],
            "notes": [entry("notes/docs")],
            ".git": [entry(".git/HEAD")],
            "worktrees": [directory("worktrees/b-lane"), directory("worktrees/a-lane"), directory("worktrees/scratch")],
            "worktrees/b-lane": [directory("worktrees/b-lane/docs")],
            "worktrees/a-lane": [entry("worktrees/a-lane/README.md"), directory("worktrees/a-lane/docs")],
            "worktrees/scratch": [entry("worktrees/scratch/x.txt")],
        ])
    }

    static func read(_ tree: FileTree) async -> Bool {
        await InboxConversationTests.until { tree.top == .read }
    }
}

/// The Docs tree's discovery rule and rows, and the Files tree read from the same store.
@MainActor @Suite struct FileTreeTests {
    @Test func docsListsTheCheckoutsAtTheTopThenUnderWorktreesEachByName() async throws {
        let directories = FakeDirectories.workspace()
        let tree = FileTree(kind: .docs)
        tree.use(directories.source(branches: ["/w/app": "main", "/w/worktrees/a-lane": "fix-login"]))
        tree.start()
        #expect(await FakeDirectories.read(tree))

        // A top-level directory with `docs` is a checkout, one without is not (`notes` has a file named docs),
        // `worktrees` itself has none; its children with `docs` follow the top level's.
        #expect(tree.checkouts.map(\.path) == ["app", "lib", "worktrees/a-lane", "worktrees/b-lane"])
        #expect(tree.checkouts.map(\.name) == ["app", "lib", "a-lane", "b-lane"])
        #expect(tree.checkouts.map(\.branch) == ["main", nil, "fix-login", nil])
        #expect(tree.rows.map(\.id) == ["app", "lib", "worktrees/a-lane", "worktrees/b-lane"])
        #expect(tree.rows.allSatisfy { $0.depth == 0 && $0.isDirectory })
        #expect(tree.rows.first?.branch == "main")

        // One listing of the directory, one of `worktrees`, one of each other candidate; `worktrees` once.
        #expect(directories.listed.first == ".")
        #expect(directories.listed.filter { $0 == "worktrees" }.count == 1)
        #expect(Set(directories.listed) == [".", "worktrees", "app", "lib", "notes", ".git",
                                            "worktrees/a-lane", "worktrees/b-lane", "worktrees/scratch"])
        #expect(directories.listed.count == 9)
    }

    @Test func aCheckoutOpensOntoItsDocsChildrenWithNoDocsRow() async throws {
        let directories = FakeDirectories.workspace()
        let tree = FileTree(kind: .docs)
        tree.use(directories.source())
        tree.start()
        #expect(await FakeDirectories.read(tree))

        tree.toggle("app")
        #expect(await InboxConversationTests.until { tree.rows.count > 4 })
        #expect(directories.listed.last == "app/docs")
        // Directories first, by name; the dotfile hidden as in the files tree; no row for `docs` itself.
        #expect(tree.rows.map(\.id) == ["app", "app/docs/issues", "app/docs/plans", "app/docs/index.md",
                                        "lib", "worktrees/a-lane", "worktrees/b-lane"])
        #expect(!tree.rows.contains { $0.content.name == "docs" })
        #expect(tree.rows[1].depth == 1)
        #expect(tree.rows[0].content.leading == .caret(expanded: true))

        // Below that it is the ordinary tree.
        tree.toggle("app/docs/plans")
        #expect(await InboxConversationTests.until { tree.rows.contains { $0.id == "app/docs/plans/one.md" } })
        #expect(tree.rows.first { $0.id == "app/docs/plans/one.md" }?.depth == 2)

        // A click on a file gives its absolute path; the arrow keys only move the highlight.
        #expect(tree.choose("app/docs/index.md", byKeyboard: true) == nil)
        #expect(tree.highlighted == "app/docs/index.md")
        #expect(tree.choose("app/docs/index.md", byKeyboard: false) == "/w/app/docs/index.md")
        #expect(tree.openHighlighted() == "/w/app/docs/index.md")

        // A click on a folder closes it and leaves no highlight, so the next click reaches it again.
        #expect(tree.choose("app/docs/plans", byKeyboard: false) == nil)
        #expect(tree.highlighted == nil)
        #expect(!tree.rows.contains { $0.id == "app/docs/plans/one.md" })
    }

    @Test func refreshKeepsTheExpansionAndANewDirectoryStartsOver() async throws {
        let directories = FakeDirectories.workspace()
        let tree = FileTree(kind: .docs)
        tree.use(directories.source())
        tree.start()
        #expect(await FakeDirectories.read(tree))
        tree.toggle("lib")
        #expect(await InboxConversationTests.until { tree.rows.contains { $0.id == "lib/docs/api.md" } })

        // A new checkout appears on refresh; the open one stays open.
        directories.entries["."]?.append(FakeDirectories.directory("site"))
        directories.entries["site"] = [FakeDirectories.directory("site/docs")]
        tree.refresh()
        #expect(await InboxConversationTests.until { tree.checkouts.contains { $0.path == "site" } && tree.top == .read })
        #expect(tree.expanded == ["lib"])
        #expect(tree.rows.contains { $0.id == "lib/docs/api.md" })

        // Showing it again with the same source keeps everything; a start does not read again.
        let listings = directories.listed.count
        tree.use(directories.source())
        tree.start()
        #expect(directories.listed.count == listings)
        #expect(tree.expanded == ["lib"])

        // Another directory is another tree.
        tree.use(directories.source(directory: "/elsewhere"))
        #expect(tree.top == .unread)
        #expect(tree.expanded.isEmpty)
        #expect(tree.rows.isEmpty)
    }

    @Test func aDirectoryWithNoCheckoutReadsAsEmpty() async throws {
        let directories = FakeDirectories(["." : [FakeDirectories.directory("src"), FakeDirectories.directory("docs")],
                                           "src": [], "docs": []])
        let tree = FileTree(kind: .docs)
        tree.use(directories.source())
        tree.start()
        #expect(await FakeDirectories.read(tree))
        // The directory's own `docs` is not a checkout: only its children can be.
        #expect(tree.checkouts.isEmpty)
        #expect(tree.rows.isEmpty)
    }

    @Test func filesListsTheDirectoryItselfDirectoriesFirst() async throws {
        let directories = FakeDirectories.workspace()
        let tree = FileTree(kind: .files)
        tree.use(directories.source())
        tree.start()
        #expect(await FakeDirectories.read(tree))
        #expect(tree.rows.map(\.id) == ["app", "lib", "notes", "worktrees", "README.md"])
        #expect(directories.listed == ["."])
        tree.toggle("app")
        #expect(await InboxConversationTests.until { tree.rows.count == 7 })
        #expect(tree.rows.map(\.id) == ["app", "app/docs", "app/src", "lib", "notes", "worktrees", "README.md"])
        tree.collapseAll()
        #expect(tree.rows.count == 5)
    }

    @Test func aFailedTopListingIsTheTreesState() async throws {
        let tree = FileTree(kind: .files)
        tree.use(FakeDirectories([:]).source())
        tree.start()
        #expect(await InboxConversationTests.until { if case .failed = tree.top { true } else { false } })
        #expect(tree.rows.isEmpty)
    }

    /// The explorer's stored tab: Docs is a value of its own; a value this build does not know shows Changes, as
    /// an older build shows Changes for "docs".
    @Test func explorerTabsReadTheStoredValueAndFallBackToChanges() {
        #expect(ExplorerTab.shown("docs", hasPullRequest: false) == .docs)
        #expect(ExplorerTab.shown("files", hasPullRequest: false) == .files)
        #expect(ExplorerTab.shown("changes", hasPullRequest: true) == .changes)
        #expect(ExplorerTab.shown("outline", hasPullRequest: false) == .outline)
        #expect(ExplorerTab.shown("pr", hasPullRequest: true) == .pr)
        #expect(ExplorerTab.shown("pr", hasPullRequest: false) == .changes)
        #expect(ExplorerTab.shown("timeline", hasPullRequest: true) == .changes)
        #expect(ExplorerTab.shown("", hasPullRequest: false) == .changes)
        #expect(ExplorerTab.docs.rawValue == "docs")
    }
}

/// The inbox panel's fixed Files and Docs tabs, the files opened from them, and the key and button that open it.
@MainActor @Suite struct InboxTreeTabTests {
    @Test func thePanelOpensOnDocsFirstThenOnTheTabLastShown() async throws {
        let (model, host) = try await InboxFilePanelTests.model()
        let files = model.inbox.files
        #expect(!files.isOpen)
        #expect(files.front == .tree(.docs))

        // Rooted at the seat's directory on the inbox's host.
        model.toggleInboxFilePanel()
        #expect(files.isOpen)
        #expect(files.front == .tree(.docs))
        #expect(files.docsTree.directory == InboxFilePanelTests.seatDirectory)
        #expect(files.docsTree.serverId == host.id)

        model.showInboxTree(.files)
        #expect(files.front == .tree(.files))
        #expect(files.filesTree.directory == InboxFilePanelTests.seatDirectory)
        model.toggleInboxFilePanel()
        #expect(!files.isOpen)
        model.toggleInboxFilePanel()
        #expect(files.front == .tree(.files))

        // A file opened in front is what the panel reopens on.
        files.open(InboxFilePanelTests.seatDirectory + "/a.md", line: nil, serverId: host.id)
        model.toggleInboxFilePanel()
        model.toggleInboxFilePanel()
        #expect(files.selected?.path == InboxFilePanelTests.seatDirectory + "/a.md")
    }

    @Test func aFileChosenInATreeOpensAsATabAndTheTreeIsKept() async throws {
        let (model, host) = try await InboxFilePanelTests.model()
        let files = model.inbox.files
        let directories = FakeDirectories.workspace()
        // The panel roots the tree at the seat's directory; the same directory listed from fake directories.
        model.toggleInboxFilePanel()
        files.docsTree.use(directories.source(serverId: host.id, directory: InboxFilePanelTests.seatDirectory))
        files.docsTree.refresh()
        #expect(await FakeDirectories.read(files.docsTree))
        files.docsTree.toggle("app")
        #expect(await InboxConversationTests.until { files.docsTree.rows.count > 4 })
        let rows = files.docsTree.rows

        // A click on a file opens it as a tab of the panel, in front; the fixed tabs stay before it.
        let path = try #require(files.docsTree.choose("app/docs/index.md", byKeyboard: false))
        model.openInboxTreeFile(path, from: .docs)
        let tab = InboxFiles.Tab(serverId: host.id, path: InboxFilePanelTests.seatDirectory + "/app/docs/index.md")
        #expect(files.tabs == [tab])
        #expect(files.front == .file(tab))

        // Docs again shows the tree as it was left, without reading it again.
        let listings = directories.listed.count
        model.showInboxTree(.docs)
        #expect(files.front == .tree(.docs))
        #expect(files.docsTree.rows == rows)
        #expect(files.docsTree.expanded == ["app"])
        #expect(directories.listed.count == listings)

        // Closing the file's tab leaves the tree in front; a fixed tab has nothing to close.
        files.select(tab)
        files.close(tab)
        #expect(files.front == .tree(.docs))
        #expect(files.isOpen)
    }

    @Test func withoutASeatTheTreesHaveNoDirectory() async throws {
        let (model, _) = try await InboxFilePanelTests.model(seatAgentId: nil)
        model.toggleInboxFilePanel()
        #expect(model.inbox.files.isOpen)
        #expect(model.inbox.files.docsTree.directory == nil)
        #expect(model.inbox.files.docsTree.top == .unread)
        model.showInboxTree(.files)
        #expect(model.inbox.files.filesTree.directory == nil)
    }

    @Test func fTogglesThePanelInTheInboxAndItsReader() async throws {
        let f = NavKeyPress(characters: "f")
        #expect(NavKeys.action(f, mode: .nav, pane: .main, main: .inbox) == .toggleFilePanel)
        #expect(NavKeys.action(f, mode: .nav, pane: .main, main: .inboxReader) == .toggleFilePanel)
        #expect(NavKeys.action(f, mode: .nav, pane: .sidebar, main: .inbox) == .toggleFilePanel)
        #expect(NavKeys.action(f, mode: .nav, pane: .main, main: .timeline) == nil)
        #expect(NavKeys.action(f, mode: .text, pane: .main, main: .inbox) == nil)
        #expect(NavKeys.action(NavKeyPress(characters: "f", control: true), mode: .nav, pane: .main, main: .inbox)
                == .move(2 * NavKeys.halfPageRows))

        let (model, _) = try await InboxFilePanelTests.model()
        model.performNav(.toggleFilePanel)
        #expect(model.inbox.files.isOpen)
        model.performNav(.toggleFilePanel)
        #expect(!model.inbox.files.isOpen)
    }

    /// The main thread's hold, in the real views, for opening a file link (the panel's cost before the trees),
    /// against opening the panel on a Docs tree with 5,000 rows expanded and switching between its tabs.
    @Test func openingThePanelOnALargeTreeCostsNoMoreThanAFileLink() async throws {
        let (model, host) = try await InboxFilePanelTests.model()
        let files = model.inbox.files
        let directories = FakeDirectories([
            ".": [FakeDirectories.directory("big")],
            "big": [FakeDirectories.directory("big/docs")],
            "big/docs": (0..<5000).map { FakeDirectories.entry(String(format: "big/docs/note-%05d.md", $0)) },
        ])
        files.docsTree.use(directories.source(serverId: host.id, directory: InboxFilePanelTests.seatDirectory))
        files.docsTree.start()
        #expect(await FakeDirectories.read(files.docsTree))
        files.docsTree.toggle("big")
        #expect(await InboxConversationTests.until { files.docsTree.rows.count == 5001 })

        let clock = ContinuousClock()
        let collapse = clock.measure { files.docsTree.toggle("big") }
        let expand = clock.measure { files.docsTree.toggle("big") }

        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 800), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: InboxView(model: model).environment(model).frame(width: 1400, height: 800))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 1400, height: 800)
        defer { window.contentView = nil; window.close() }
        #expect(await InboxConversationTests.until {
            view.layoutSubtreeIfNeeded()
            return !InboxMessageBlocksTests.textViews(in: view).isEmpty
        })

        // A file link, then closing the panel it opened.
        let link = clock.measure {
            _ = model.openInboxLink(InboxFilePanelTests.link("/home/owner/dev/app/notes.md"))
            view.layoutSubtreeIfNeeded()
        }
        files.closeAll()
        view.layoutSubtreeIfNeeded()

        let open = clock.measure {
            model.toggleInboxFilePanel()
            view.layoutSubtreeIfNeeded()
        }
        #expect(files.front == .tree(.docs))
        let toFiles = clock.measure {
            model.showInboxTree(.files)
            view.layoutSubtreeIfNeeded()
        }
        let toDocs = clock.measure {
            model.showInboxTree(.docs)
            view.layoutSubtreeIfNeeded()
        }
        print("inbox-tree-cost link=\(link) open-docs-5000=\(open) to-files=\(toFiles) to-docs-5000=\(toDocs) "
              + "rebuild-collapse=\(collapse) rebuild-expand-5000=\(expand)")
        // The tree's rows are laid out lazily: its cost does not grow with its 5,000 rows past a file link's.
        let bound = max(link * 2, .milliseconds(100))
        #expect(open < bound, "opening on Docs \(open), a file link \(link)")
        #expect(toDocs < bound, "switching to Docs \(toDocs), a file link \(link)")
        #expect(expand < .milliseconds(50), "rebuilding 5,000 rows \(expand)")
    }
}
#endif
