import Foundation
import Observation
import PaseoKit

extension AppModel {
    /// Use the same seat projects as the sidebar on both platforms, even before the sidebar has been drawn.
    func discussionWorkspace(on host: HostStore) -> Workspace? {
        guard host === inboxHost, host.state == .connected else { return nil }
        let seats = SeatSidebarFilter.make(serverId: host.id, seatIds: inbox.seatAgentIds,
                                           agents: host.agents, workspaces: host.workspaces)
        return WorkshopDiscussion.workspace(in: host.workspaces, seatProjects: seats?.projectIds ?? [])
    }
}

@MainActor @Observable
final class WorkshopDiscussionModel {
    private(set) var host: HostStore?
    private(set) var workspace: Workspace?
    private(set) var choice = WorkshopModelChoice.initial
    private(set) var providerName = ""
    private(set) var providers: [ComposerMenuOptions.Choice] = []
    private(set) var missing: WorkshopModelChoice.Requirement?
    private(set) var error: String?
    private(set) var loading = true
    private(set) var creating = false

    private func workspaceUnavailable() {
        host = nil
        workspace = nil
        error = String(localized: "The Strength Architect workspace is unavailable on the inbox host.", bundle: AppBuild.resources)
    }

    func load(_ app: AppModel) async {
        loading = true
        error = nil
        defer { loading = false }
        guard let host = app.inboxHost, let workspace = app.discussionWorkspace(on: host) else {
            workspaceUnavailable()
            return
        }

        await host.loadProviders(cwd: workspace.directory)
        guard !Task.isCancelled else { return }
        guard host === app.inboxHost, host.state == .connected else {
            workspaceUnavailable()
            return
        }
        self.host = host
        self.workspace = workspace
        updateCatalog()
    }

    func updateCatalog() {
        guard let host else { return }
        let entries = host.providers
        providers = WorkshopModelChoice.providers(in: entries).map {
            .init(id: $0, label: ProviderName.display($0, entries: entries))
        }
        providerName = ProviderName.display(choice.provider, entries: entries)
        missing = choice.missing(in: entries)
    }

    func select(_ selection: WorkshopModelChoice) {
        guard !creating, let host else { return }
        choice = selection
        providerName = ProviderName.display(choice.provider, entries: host.providers)
        missing = choice.missing(in: host.providers)
        error = nil
    }

    var canOpen: Bool { !loading && !creating && host != nil && missing == nil }

    func open(_ app: AppModel) async -> Bool {
        guard !Task.isCancelled, canOpen, let host, let workspace else { return false }
        guard let current = app.discussionWorkspace(on: host), current.id == workspace.id,
              current.directory == workspace.directory else {
            workspaceUnavailable()
            return false
        }

        // The catalog can change between the last render and the click.
        updateCatalog()
        guard missing == nil else { return false }
        creating = true
        error = nil
        defer { creating = false }
        do {
            let id = try await host.createAgent(workspace: current, provider: choice.provider, model: choice.model,
                                                modeId: nil, thinkingOptionId: choice.thinking, prompt: "")
            guard !Task.isCancelled else { return false }
            guard host === app.inboxHost, let agent = host.agent(id), choice.matches(agent, in: current) else {
                error = String(localized: "Session \(id) was created. Check its host, workspace and model settings before continuing.", bundle: AppBuild.resources)
                return false
            }
            app.openSeatSession(AgentRef(serverId: host.id, agentId: id))
            return true
        } catch {
            self.error = String(describing: error)
            return false
        }
    }
}
