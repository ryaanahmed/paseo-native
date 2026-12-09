import Foundation
import Observation
import PaseoKit

// A file tree read through the host's directory listing: the store behind a tree that lives longer than its view.
// It holds what each expanded directory listed, sorted once when the listing arrives, and the flattened rows the
// list draws, rebuilt once per expansion, collapse or arriving listing. Only expanded directories are read, so a
// large tree costs what is open of it, never the whole tree.

/// How a tree orders a directory: directories first, then by name, newest or largest. Dotfiles are left out unless
/// shown. The workspace file tree's two settings.
struct FileTreeOrder: Equatable, Sendable {
    var showHidden = false
    /// "name", "modified" or "size".
    var sort = "name"

    static let showHiddenKey = "files.showHidden"
    static let sortKey = "files.sort"

    /// The order the workspace file tree was last set to.
    @MainActor static var stored: FileTreeOrder {
        FileTreeOrder(showHidden: AppDefaults.store.bool(forKey: showHiddenKey),
                      sort: AppDefaults.store.string(forKey: sortKey) ?? "name")
    }

    func sorted(_ entries: [FileEntry]) -> [FileEntry] {
        entries.filter { showHidden || !$0.name.hasPrefix(".") }.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            switch sort {
            case "modified": return (a.modifiedAt ?? .distantPast) > (b.modifiedAt ?? .distantPast)
            case "size": return a.size > b.size
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }
}

/// What a files-tree row shows, as in the stock tree: one leading mark and the name. A folder's mark is its
/// disclosure caret; a file's is its file-type icon. Rows carry no size, date or other metadata.
struct FileTreeRowContent: Equatable {
    enum Leading: Equatable {
        case caret(expanded: Bool)
        case loading
        case fileIcon(String)
    }

    let leading: Leading
    let name: String
    /// Dotfiles draw in the muted colour.
    let muted: Bool

    init(name: String, isDirectory: Bool, expanded: Bool, loading: Bool) {
        if isDirectory {
            leading = loading ? .loading : .caret(expanded: expanded)
        } else {
            leading = .fileIcon(Self.icon(for: name))
        }
        self.name = name
        muted = name.hasPrefix(".")
    }

    static func icon(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "svg", "heic": "photo"
        case "md", "txt": "doc.text"
        case "json", "yml", "yaml", "toml", "plist": "curlybraces"
        case "swift", "ts", "tsx", "js", "py", "go", "rs", "java", "kt", "c", "h", "m", "rb", "sh": "chevron.left.forwardslash.chevron.right"
        case "pdf": "doc.richtext"
        case "zip", "gz", "tar": "archivebox"
        default: "doc"
        }
    }
}

/// One row of a tree as the list draws it.
struct FileTreeRow: Equatable, Identifiable {
    /// The row's path relative to the tree's directory; unique in the tree.
    let id: String
    let content: FileTreeRowContent
    let isDirectory: Bool
    let depth: Int
    /// A checkout's branch, drawn after its name.
    let branch: String?
}

@MainActor @Observable
final class FileTree {
    /// Files: the directory's own tree. Docs: the checkouts under the directory, each opening onto its `docs`
    /// directory's children.
    enum Kind: Equatable {
        case files, docs
    }

    /// Where the tree reads from: a directory on a host, the call that lists one of its directories, and the
    /// branch the client already knows for a directory, if any.
    struct Source: Sendable {
        let serverId: String
        /// Absolute on that host.
        let directory: String
        let order: FileTreeOrder
        /// Lists a directory given relative to `directory` ("." is `directory` itself); entry paths come back
        /// relative to `directory` too.
        let list: @MainActor @Sendable (String) async throws -> [FileEntry]
        /// The branch of a checkout, by its absolute path, when the client already holds it.
        let branch: @MainActor @Sendable (String) -> String?
    }

    /// A directory directly under the tree's directory, or directly under its `worktrees` directory, that holds
    /// a `docs` directory.
    struct Checkout: Equatable {
        let name: String
        /// Relative to the tree's directory.
        let path: String
        let branch: String?

        var docsPath: String { path + "/docs" }
    }

    /// The read of the tree's top level: the directory's listing, or the checkouts.
    enum TopState: Equatable {
        case unread, reading, read
        case failed(String)
    }

    let kind: Kind
    /// The directory shown, absolute on `serverId`; nil until the tree is given a source.
    private(set) var directory: String?
    private(set) var serverId: String?
    private(set) var top: TopState = .unread
    /// Docs: the checkouts found, in their order. Empty until the first discovery ends.
    private(set) var checkouts: [Checkout] = []
    /// What the list draws.
    private(set) var rows: [FileTreeRow] = []
    private(set) var expanded: Set<String> = []
    /// The row the list highlights; the arrow keys move it without opening anything.
    var highlighted: String?

    @ObservationIgnored private var source: Source?
    /// Sorted listings by directory key: "." for the top of the files tree, a checkout's path for its docs
    /// directory, an entry's path for any directory below.
    @ObservationIgnored private var children: [String: [FileEntry]] = [:]
    @ObservationIgnored private var topRead: Task<Void, Never>?
    @ObservationIgnored private var loads: [String: Task<Void, Never>] = [:]

    init(kind: Kind) {
        self.kind = kind
    }

    /// Gives the tree its source. The same directory on the same host keeps what is read and expanded; another one
    /// starts the tree over.
    func use(_ source: Source) {
        defer { self.source = source }
        guard source.serverId != serverId || source.directory != directory else { return }
        topRead?.cancel()
        topRead = nil
        for load in loads.values { load.cancel() }
        loads = [:]
        children = [:]
        checkouts = []
        expanded = []
        highlighted = nil
        top = .unread
        serverId = source.serverId
        directory = source.directory
        rebuild()
    }

    /// Reads the top level the first time the tree shows. Later reads come only from `refresh`.
    func start() {
        guard top == .unread else { return }
        readTop()
    }

    /// Reads the top level again, and every expanded directory, keeping the expansion.
    func refresh() {
        guard source != nil else { return }
        readTop()
        for key in expanded { load(key) }
    }

    func collapseAll() {
        guard !expanded.isEmpty else { return }
        expanded = []
        rebuild()
    }

    func toggle(_ id: String) {
        if expanded.contains(id) {
            expanded.remove(id)
            rebuild()
            return
        }
        expanded.insert(id)
        if children[id] == nil { load(id) } else { rebuild() }
    }

    /// A row chosen by a click, or by the arrow keys moving the highlight. A click on a directory opens or closes
    /// it and leaves no highlight, so the next click on it reaches the list's selection again; a click on a file
    /// returns its absolute path to open. The arrow keys only move the highlight.
    func choose(_ id: String?, byKeyboard: Bool) -> String? {
        highlighted = id
        guard !byKeyboard, let id, let row = rows.first(where: { $0.id == id }) else { return nil }
        if row.isDirectory {
            highlighted = nil
            toggle(id)
            return nil
        }
        return absolutePath(of: id)
    }

    /// Return on the highlighted row: opens or closes a directory, returns a file's absolute path to open.
    func openHighlighted() -> String? {
        guard let id = highlighted, let row = rows.first(where: { $0.id == id }) else { return nil }
        if row.isDirectory {
            toggle(id)
            return nil
        }
        return absolutePath(of: id)
    }

    func absolutePath(of id: String) -> String? {
        guard let directory else { return nil }
        return (directory.hasSuffix("/") ? directory : directory + "/") + id
    }

    // MARK: Reading

    private func readTop() {
        guard let source else { return }
        topRead?.cancel()
        top = .reading
        let kind = kind
        topRead = Task { [weak self] in
            var entries: [FileEntry] = []
            var found: [Checkout] = []
            var failure: String?
            do {
                switch kind {
                case .files: entries = try await Self.sortedOffMain(try await source.list("."), order: source.order)
                case .docs: found = try await Self.discoverCheckouts(source)
                }
            } catch {
                failure = "\(error)"
            }
            guard let self, !Task.isCancelled else { return }
            if let failure {
                self.top = .failed(failure)
                return
            }
            switch kind {
            case .files: self.children["."] = entries
            case .docs: self.checkouts = found
            }
            self.top = .read
            self.rebuild()
        }
    }

    /// Lists one expanded directory. A failed listing leaves what was there.
    private func load(_ key: String) {
        guard let source, loads[key] == nil else { return }
        let path = kind == .docs && checkouts.contains(where: { $0.path == key }) ? key + "/docs" : key
        loads[key] = Task { [weak self] in
            let entries = try? await source.list(path)
            let sorted = await Self.sortedOffMain(entries ?? [], order: source.order)
            guard let self, !Task.isCancelled else { return }
            self.loads[key] = nil
            if entries != nil { self.children[key] = sorted }
            self.rebuild()
        }
        rebuild()
    }

    nonisolated private static func sortedOffMain(_ entries: [FileEntry], order: FileTreeOrder) async -> [FileEntry] {
        await Task.detached(priority: .userInitiated) { order.sorted(entries) }.value
    }

    /// The checkouts under the source's directory: its own directories that hold a `docs` directory, by name,
    /// then those of its `worktrees` directory, by name. One listing of the directory, one of `worktrees`, and
    /// one of each candidate not listed already, all in flight at once.
    static func discoverCheckouts(_ source: Source) async throws -> [Checkout] {
        func byName(_ entries: [FileEntry]) -> [FileEntry] {
            entries.filter(\.isDirectory).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        let rootDirectories = byName(try await source.list("."))
        var listed: [String: [FileEntry]] = [:]
        var candidates = rootDirectories
        if let worktrees = rootDirectories.first(where: { $0.name == "worktrees" }) {
            let inner = (try? await source.list(worktrees.path)) ?? []
            listed[worktrees.path] = inner
            candidates += byName(inner)
        }

        // Each candidate's own listing says whether it holds `docs`.
        let unlisted = candidates.map(\.path).filter { listed[$0] == nil }
        // Every request is sent before the first answer is awaited, so they are in flight together.
        let probes = unlisted.map { path in (path, Task { try? await source.list(path) }) }
        for (path, probe) in probes {
            if let entries = await probe.value { listed[path] = entries }
        }

        let base = source.directory.hasSuffix("/") ? source.directory : source.directory + "/"
        return candidates
            .filter { candidate in listed[candidate.path]?.contains { $0.isDirectory && $0.name == "docs" } == true }
            .map { Checkout(name: $0.name, path: $0.path, branch: source.branch(base + $0.path)) }
    }

    // MARK: Rows

    /// Flattens what is expanded into rows: the walk covers the rows on show, not the whole tree.
    private func rebuild() {
        var out: [FileTreeRow] = []
        func walk(_ key: String, _ depth: Int) {
            for entry in children[key] ?? [] {
                let isExpanded = entry.isDirectory && expanded.contains(entry.path)
                out.append(FileTreeRow(id: entry.path,
                                       content: FileTreeRowContent(name: entry.name, isDirectory: entry.isDirectory,
                                                                   expanded: isExpanded, loading: loads[entry.path] != nil),
                                       isDirectory: entry.isDirectory, depth: depth, branch: nil))
                if isExpanded { walk(entry.path, depth + 1) }
            }
        }
        switch kind {
        case .files:
            walk(".", 0)
        case .docs:
            for checkout in checkouts {
                let isExpanded = expanded.contains(checkout.path)
                out.append(FileTreeRow(id: checkout.path,
                                       content: FileTreeRowContent(name: checkout.name, isDirectory: true,
                                                                   expanded: isExpanded, loading: loads[checkout.path] != nil),
                                       isDirectory: true, depth: 0, branch: checkout.branch))
                if isExpanded { walk(checkout.path, 1) }
            }
        }
        rows = out
    }
}

extension FileTree.Source {
    /// A directory on a host, listed through the host's file explorer. A checkout's branch comes from the host's
    /// workspace list, which the client already holds; a checkout that is no workspace shows none.
    @MainActor static func on(_ host: HostStore, directory: String) -> Self {
        FileTree.Source(
            serverId: host.id, directory: directory, order: .stored,
            list: { [weak host] path in
                guard let host else { throw CancellationError() }
                return try await host.listDirectory(cwd: directory, path: path)
            },
            branch: { [weak host] path in
                host?.workspaces.values.first { $0.directory == path || $0.directory == path + "/" }?.currentBranch
            })
    }
}
