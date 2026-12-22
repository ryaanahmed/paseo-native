import Foundation
import Observation
import PaseoKit

extension AppModel {
    /// Use the same seat projects as the sidebar on both platforms, even before the sidebar has been drawn.
    func discussionWorkspace(on host: HostStore) -> WorkshopDiscussion.Root? {
        guard host === inboxHost, host.state == .connected else { return nil }
        let seats = SeatSidebarFilter.make(serverId: host.id, seatIds: inbox.seatAgentIds,
                                           agents: host.agents, workspaces: host.workspaces)
        return WorkshopDiscussion.workspace(in: host.workspaces, seatProjects: seats?.projectIds ?? [])
    }
}

/// Only a parked plan without a holder can start here.
/// A paused holder needs a handover, even if that session is unreachable.
struct WorkshopStart: Equatable {
    let id: String
    let name: String
    let root: String
    let generation: Int

    init?(_ record: SeatRecord) {
        guard record.assignmentState == "paused", let generation = record.generation, generation > 0,
              !record.hasHolder, record.coordinatorAgentId == nil,
              let id = record.assignmentId, id.wholeMatch(of: /[a-z][a-z0-9-]{0,79}/) != nil,
              let root = record.plans.first?.root, !root.isEmpty else { return nil }
        self.id = id
        name = record.seat
        self.root = root
        self.generation = generation
    }

    // The registry performs the claim under lock. Never infer authority from session creation.
    func request(resumeImplementation: Bool) -> String {
        let direction = resumeImplementation ? """
        Ryaan chose Resume implementation. Record this direction in plan Status. Check the governing
        contracts and carry approved work through review, submission and verified plan closure.
        Use close-plan for product plans. Confirm what landed, reconcile remaining obligations and report
        the result through workspace-inbox. Do not close a plan with unowned work or missing evidence.
        Preserve independent holds, design and first-path reviews and release rules. Route open design
        decisions to Ryaan or Hanley through the Inbox. Continue independent work without another go-ahead.
        If blocked with no runnable work, report the blocker and next move in the Inbox before going idle.
        """ : """
        This starts planning only. Leave the plan's status and all holds intact. Do not start
        implementation, dispatch, submit, release or make hosted changes from this request.
        Before going idle send Ryaan the current position and recommended next move through
        workspace-inbox. Reuse the relevant thread or use bin/inbox ask without options for
        this requested answer. Only use a decision card for a real decision.
        """
        return """
        Start as Karigar for the existing Karkhana plan with ID \(id). Use workspace-orchestration.
        Read bin/assignment show --id \(id). Only proceed if paused at generation \(generation)
        with no current holder. Use its exact name and root with bin/assignment register --id \(id)
        --generation \(generation) --name <name> --plan <root> from this session. Never replace or transfer.
        If uncertain, check show again. Stop unless this session is the active holder.
        Read bin/assignment brief --id \(id) and the plan Status. Reconcile outstanding mail,
        returns and holds. Check the live records before carrying forward historical pauses.
        \(direction)
        """
    }
}

@MainActor @Observable
final class WorkshopDiscussionModel {
    private(set) var host: HostStore?
    private(set) var workspace: WorkshopDiscussion.Root?
    private(set) var choice: WorkshopModelChoice
    private(set) var submitted = false
    private(set) var deliveryUncertain = false
    let target: SeatRecord?
    let start: WorkshopStart?
    var resumeImplementation = false

    var openingRequest: String? {
        start?.request(resumeImplementation: resumeImplementation) ?? source?.discussionRequest
    }

    let source: WorkshopInventory.Item?

    init(target: SeatRecord? = nil, source: WorkshopInventory.Item? = nil) {
        self.source = source
        self.target = target
        start = target.flatMap(WorkshopStart.init)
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
        guard let target, start == nil else { return true }
        guard target.assignmentState == "active" || (target.assignmentId == nil && target.seat == "Ustad") else { return false }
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
            error = String(localized: "The assignment changed. Refresh Karkhana.", bundle: AppBuild.resources)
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
        guard app.discussionWorkspace(on: host) == workspace else {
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
            if let start {
                // A different device may have started this project while the picker was open.
                guard let client = app.inboxClient(),
                      let live = try await client.seatState(seat: start.name).seats.first(where: { $0.assignmentId == start.id }),
                      WorkshopStart(live) == start, host === app.inboxHost,
                      app.discussionWorkspace(on: host) == workspace, !Task.isCancelled else {
                    error = String(localized: "The assignment changed. Refresh Karkhana.", bundle: AppBuild.resources)
                    app.seats.wake.wake()
                    return false
                }
            } else if let target {
                return try await requestChange(app, target, host)
            }
            // Never retry a launch from this sheet after an ambiguous response.
            let request = openingRequest
            if request != nil { deliveryUncertain = true }
            // Give the discussion its own chat without sending anything until the daemon confirms the settings.
            var config: [String: JSONValue] = ["provider": .string(choice.provider), "model": .string(choice.model),
                                               "cwd": .string(workspace.directory)]
            let mode = choice.launchMode(in: host.providers)
            if let mode { config["modeId"] = .string(mode) }
            if let thinking = choice.thinking { config["thinkingOptionId"] = .string(thinking) }
            let (workspaceId, agentId) = try await host.createWorkspace(source: workspace.source, agentConfig: config)
            guard !Task.isCancelled else { return false }
            guard let id = agentId else {
                throw HostStore.ActionError.rejected(String(localized: "工作区已创建，但会话没有启动", bundle: AppBuild.resources))
            }
            guard host === app.inboxHost, let workspaceId, let created = host.workspaces[workspaceId],
                  WorkshopDiscussion.Root(created) == workspace,
                  let agent = host.agent(id), choice.matches(agent, in: created, mode: mode) else {
                error = String(localized: "Session \(id) was created. Check its host, workspace and model settings before continuing.", bundle: AppBuild.resources)
                return false
            }
            if let request {
                do {
                    try await host.send(request, to: id, steer: true)
                } catch {
                    self.error = String(localized: "Check session \(id) before retrying. Start may have reached it.", bundle: AppBuild.resources)
                    return false
                }
                app.seats.wake.wake()
                app.inbox.wake.wake()
            }
            app.openSeatSession(AgentRef(serverId: host.id, agentId: id))
            return true
        } catch {
            self.error = String(describing: error)
            return false
        }
    }
}
