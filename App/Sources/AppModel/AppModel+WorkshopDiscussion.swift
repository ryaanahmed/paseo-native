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
    private(set) var choice: WorkshopModelChoice
    private(set) var submitted = false
    private(set) var deliveryUncertain = false
    let target: SeatRecord?

    init(target: SeatRecord? = nil) {
        self.target = target
        if let provider = target?.provider, let model = target?.model {
            choice = WorkshopModelChoice(provider: provider, model: model, thinking: target?.thinking)
        } else {
            choice = .initial
        }
    }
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

    var canOpen: Bool {
        guard !loading, !creating, !deliveryUncertain, !submitted, host != nil, missing == nil else { return false }
        guard let target else { return true }
        return target.provider != choice.provider || target.model != choice.model || target.thinking != choice.thinking
    }

    // A request goes to the current holder. Only the lifecycle procedure can transfer authority.
    static func sameHolder(_ target: SeatRecord, _ live: SeatRecord) -> Bool {
        target.agentId != nil && target.agentId == live.agentId && target.seat == live.seat
            && target.assignmentId == live.assignmentId && target.generation == live.generation
            && (live.assignmentState == "active" || (live.assignmentId == nil && live.seat == "Ustad"))
    }

    private func requestChange(_ app: AppModel, _ target: SeatRecord, _ host: HostStore) async throws -> Bool {
        guard let client = app.inboxClient(),
              let live = try await client.seatState(seat: target.seat).seats.first(where: { $0.seat == target.seat }),
              Self.sameHolder(target, live), host === app.inboxHost, !Task.isCancelled else {
            error = String(localized: "The assignment changed. Refresh Workshop.", bundle: AppBuild.resources)
            return false
        }
        let reasoning = choice.thinking ?? "no reasoning option"
        let request = """
        Change the model for \(target.seat) to \(choice.provider) / \(choice.model) / \(reasoning).
        This request is for session \(live.agentId ?? "") only. Check current custody before acting.
        Use the authorized handover procedure, preserving open work, decisions, holds and service coverage.
        Keep the current model if the selection is unavailable. Confirm once the actual session is verified.
        """
        // Delivery may succeed even if its acknowledgement is lost. Let the user inspect the Inbox.
        deliveryUncertain = true
        do {
            _ = try await client.write(seat: target.seat, subject: "Change model", text: request, delivery: .steer)
        } catch {
            self.error = String(localized: "Check the Inbox before sending another request.", bundle: AppBuild.resources)
            return false
        }
        submitted = true
        deliveryUncertain = false
        app.inbox.wake.wake()
        return false
    }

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
            if let target { return try await requestChange(app, target, host) }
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
