// What a link in a message does, handed to the text views through the environment as one object.

import PaseoKit
import SwiftUI

/// The two things a link in a message can do: `open` is the `openURL` action (file links, command links,
/// anything else to the system), `openInApp` shows a web page in a browser tab of the workspace.
///
/// A view that shows a conversation makes one and keeps it for its life. The environment then carries the
/// same object and the same `OpenURLAction` on every pass, so the text views and table cells below it do not
/// run their bodies again when the conversation's view does. A closure built in `body` would be a new value
/// on each pass, and every view reading it would re-run.
@MainActor final class LinkActions {
    let open: OpenURLAction
    let openInApp: (@MainActor (URL) -> Void)?

    init(open: OpenURLAction, openInApp: (@MainActor (URL) -> Void)?) {
        self.open = open
        self.openInApp = openInApp
    }
}

private struct LinkActionsKey: EnvironmentKey {
    static let defaultValue: LinkActions? = nil
}

extension EnvironmentValues {
    var linkActions: LinkActions? {
        get { self[LinkActionsKey.self] }
        set { self[LinkActionsKey.self] = newValue }
    }
}

extension View {
    /// Sets both the system `openURL` action and the in-app browser route from one kept object.
    func linkActions(_ links: LinkActions) -> some View {
        environment(\.openURL, links.open).environment(\.linkActions, links)
    }
}

/// Opens a web link as a browser tab in `workspace`; nothing happens outside a workspace.
@MainActor private func openInBrowserTab(_ url: URL, host: HostStore, workspace: Workspace?, model: AppModel?) {
    guard let workspace, let model else { return }
    model.select(.browser(url.absoluteString), in: WorkspaceRef(serverId: host.id, workspaceId: workspace.id))
}

/// Where a session's links go. Everything that can change while the session is open (the workspace, the
/// agent's cwd, the commands the session knows) is read when the link is clicked.
@MainActor final class SessionLinks {
    private let host: HostStore
    private let agentId: String
    /// Set by the session view when it appears; the view's `AppModel` comes from its environment.
    var model: AppModel?
    /// Kept current by the session view.
    var workspace: Workspace?
    /// Counts file link clicks, so a later click wins over a path lookup that finishes late.
    private var clicks = 0

    private(set) lazy var actions = LinkActions(
        open: OpenURLAction { [weak self] url in self?.open(url) ?? .discarded },
        openInApp: { [weak self] url in
            guard let self else { return }
            openInBrowserTab(url, host: host, workspace: workspace, model: model)
        })

    init(host: HostStore, agentId: String, workspace: Workspace?) {
        self.host = host
        self.agentId = agentId
        self.workspace = workspace
    }

    /// `paseo-file:` links open the file in a tab of this workspace; relative paths are relative to the agent's cwd.
    func open(_ url: URL) -> OpenURLAction.Result {
        if let name = CommandLink.name(url) {
            // A command this session knows goes into the draft (not sent); otherwise a `/name` link keeps its path meaning.
            let host = host, agentId = agentId
            Task {
                let known = await host.listCommands(agentId).contains { $0.name == name || $0.name == "/" + name }
                if known { NotificationCenter.default.post(name: .appendToComposer, object: "/" + name) }
                else if url.scheme == FileLink.scheme { _ = self.openFile(url) }
            }
            return .handled
        }
        return openFile(url)
    }

    private func openFile(_ url: URL) -> OpenURLAction.Result {
        guard let (path, line) = FileLink.parse(url) else { return .systemAction }
        guard let workspace, let model else { return .discarded }
        let ref = WorkspaceRef(serverId: host.id, workspaceId: workspace.id)
        var abs = path
        if abs.hasPrefix("~/"), let home = host.homeDirectory { abs = home + abs.dropFirst(1) }
        let relative = !abs.hasPrefix("/")
        let base = host.agents[agentId]?.cwd ?? workspace.directory
        if relative { abs = base + "/" + abs }
        abs = (abs as NSString).standardizingPath
        guard relative else { model.openFile(abs, line: line, in: ref); return .handled }
        // A relative path missing at the root may live in a nested repo (`schema/x.md` → `repo-a/schema/x.md`):
        // the exact path wins, then a search hit ending with it; otherwise the original (and its not-found message).
        clicks += 1
        let click = clicks, target = abs, host = host
        Task {
            var resolved = target
            if await !host.fileExists(target) {
                let name = (path as NSString).lastPathComponent
                let hits = await host.pathSuggestions(cwd: base, query: name)
                if let hit = hits.first(where: { !$0.isDirectory && ($0.path == path || $0.path.hasSuffix("/" + path)) }) {
                    resolved = hit.path.hasPrefix("/") ? hit.path : (base + "/" + hit.path as NSString).standardizingPath
                }
            }
            // A later click wins over a lookup that finishes late.
            if click == self.clicks { model.openFile(resolved, line: line, in: ref) }
        }
        return .handled
    }
}

/// Where a provider subagent's links go: file links open relative to the parent session's cwd.
@MainActor final class SubagentLinks {
    private let host: HostStore
    private let parentAgentId: String
    /// Set by the subagent tab when it appears; the tab's `AppModel` comes from its environment.
    var model: AppModel?
    /// Kept current by the subagent tab.
    var workspace: Workspace?

    private(set) lazy var actions = LinkActions(
        open: OpenURLAction { [weak self] url in self?.open(url) ?? .discarded },
        openInApp: { [weak self] url in
            guard let self else { return }
            openInBrowserTab(url, host: host, workspace: workspace, model: model)
        })

    init(host: HostStore, parentAgentId: String, workspace: Workspace?) {
        self.host = host
        self.parentAgentId = parentAgentId
        self.workspace = workspace
    }

    /// `paseo-file:` links open the file in a tab of this workspace; relative paths are relative to the parent's cwd.
    func open(_ url: URL) -> OpenURLAction.Result {
        guard let (path, line) = FileLink.parse(url) else { return .systemAction }
        guard let workspace, let model else { return .discarded }
        var abs = path
        if abs.hasPrefix("~/"), let home = host.homeDirectory { abs = home + abs.dropFirst(1) }
        if !abs.hasPrefix("/") { abs = (host.agent(parentAgentId)?.cwd ?? workspace.directory) + "/" + abs }
        abs = (abs as NSString).standardizingPath
        model.openFile(abs, line: line, in: WorkspaceRef(serverId: host.id, workspaceId: workspace.id))
        return .handled
    }
}
