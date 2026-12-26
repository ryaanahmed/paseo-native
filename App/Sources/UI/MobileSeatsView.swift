#if os(iOS)
import PaseoKit
import SwiftUI

struct MobileSeatsView: View {
    @Environment(AppModel.self) private var model

    @State private var writing = false
    @State private var showingSessions = false

    var body: some View {
        let detail = model.seats.workshop.detail
        let reading = model.inbox.selection != nil
        ZStack {
            // The phone detail column has no push stack. Keep the directory
            // mounted so Back restores the same search and scroll position.
            WorkshopDirectory()
                .refreshable { await model.pollSeats(force: true) }
                .opacity(detail == nil && !reading ? 1 : 0)
                .disabled(detail != nil || reading)
                .allowsHitTesting(detail == nil && !reading)
                .accessibilityHidden(detail != nil || reading)
            if let detail {
                project(detail)
                    .id(detail.card.id)
                    .opacity(reading ? 0 : 1)
                    .disabled(reading)
                    .allowsHitTesting(!reading)
                    .accessibilityHidden(reading)
            }
            if reading { MobileInboxView() }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle(detail?.card.name ?? String(localized: "Karkhana", bundle: AppBuild.resources))
        .navigationBarBackButtonHidden(reading || detail != nil)
        .toolbar {
            if !reading {
                if detail != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Karkhana", systemImage: "chevron.left") { model.seats.workshop.select(nil) }
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if detail == nil {
                        Button("Project sessions", systemImage: "person.2") { showingSessions = true }
                    }
                    WorkshopDiscussionButton()
                    Button("Write", systemImage: "square.and.pencil") {
                        model.prepareWorkshopMessage(project: detail?.card.id)
                        writing = true
                    }
                    .disabled(model.inbox.busy)
                }
            }
        }
        .sheet(isPresented: $showingSessions) {
            NavigationStack { MobileProjectSessions() }
        }
        .sheet(isPresented: $writing) { MobileInboxWriteView() }
        .task { await model.followSeatsPage() }
    }

    private func project(_ detail: WorkshopDetail) -> some View {
        let card = detail.card
        return List {
            if let plan = detail.startablePlan {
                WorkshopDiscussionButton(target: plan).buttonStyle(.borderedProminent)
                if let source = plan.plans.first { ParkedPlanSummary(plan: source).id(source.root) }
            }
            MobileSeatState(card: card)
            ForEach(card.conversations) { conversation in
                Button { model.openSeatConversation(conversation.id, project: card.id) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(conversation.subject)
                        Text(conversation.waitingOn).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(card.plans) { plan in
                MobileSeatPlan(plan: plan, seatAgentId: card.agentId)
            }
            WorkshopRecords(detail: detail)
        }
        .refreshable { await model.pollSeats(force: true) }
    }
}

private struct MobileSeatState: View {
    let card: SeatCard
    @Environment(AppModel.self) private var model
    @State private var showingWorkers = false

    var body: some View {
        let primary = card.primarySession
        if let coordinator = card.coordinatorSession {
            sessionButton(primary)
            sessionButton(coordinator)
        } else if let session = primary.session {
            Button {
                model.openSeatSession(session)
            } label: {
                Label(primary.status, systemImage: "bubble.left")
            }
        } else {
            Text(primary.status).foregroundStyle(.secondary)
        }

        if let workers = card.workers {
            Button {
                showingWorkers = true
            } label: {
                Label(workers, systemImage: "person.2")
            }
            .sheet(isPresented: $showingWorkers) {
                SeatWorkersList(parents: card.workerParents) { showingWorkers = false }
                    .presentationDetents([.medium, .large])
            }
        }
    }

    private func sessionButton(_ line: SeatSessionLine) -> some View {
        Button { model.openSeatSession(line.session) } label: {
            SeatSessionLabel(line: line)
        }
        .disabled(line.session == nil)
    }
}

/// Include children whose parent has left the directory, even when no project card can list them.
@MainActor @Observable final class ProjectSessions {
    struct Row: Identifiable, Equatable, Sendable {
        let id: AgentRef
        let title: String
    }

    private(set) var rows: [Row] = []

    func load(_ model: AppModel) async {
        guard let host = model.inboxHost, let filter = model.seatSidebarFilter() else { return }
        let agents = host.agents
        let workspaces = host.workspaces
        let runs = model.seats.workerRuns
        let result = await Task.detached {
            var sessions: [Row] = []
            for agent in agents.values where agent.archivedAt == nil && !agent.isScheduledRun {
                guard filter.hides(agent, on: filter.serverId, workspaces: workspaces) else { continue }
                let ref = AgentRef(serverId: filter.serverId, agentId: agent.id)
                sessions.append(Row(id: ref, title: WorkerNaming.title(of: agent, runs: runs)))
            }
            return sessions.sorted { ($0.title, $0.id.agentId) < ($1.title, $1.id.agentId) }
        }.value
        if !Task.isCancelled { rows = result }
    }
}

private struct MobileProjectSessions: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var sessions = ProjectSessions()

    var body: some View {
        List(sessions.rows) { row in
            Button(row.title) {
                dismiss()
                model.openSeatSession(row.id)
            }
        }
        .navigationTitle("Project sessions")
        .task { await sessions.load(model) }
    }
}

private struct MobileSeatPlan: View {
    let plan: SeatPlanLine
    let seatAgentId: String?
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            planFile(plan.name, path: plan.namePath).font(.headline)
            ForEach(plan.links) { link in
                planFile(link.title, path: link.path)
            }
            if let progress = plan.progress {
                progressLine(progress.total)
                if let unmarked = progress.unmarked {
                    Text(unmarked).font(.footnote).foregroundStyle(Theme.destructive)
                }
                if let label = progress.filesLabel {
                    DisclosureGroup(label) {
                        ForEach(progress.files) { file in
                            VStack(alignment: .leading, spacing: 4) {
                                planFile(file.name, path: file.path)
                                progressLine(file.line)
                                ForEach(file.parents) { parent in
                                    Text(parent.row).monospacedDigit()
                                    progressLine(parent.line)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            if !plan.stale.isEmpty {
                Text(plan.staleHeading).font(.footnote).foregroundStyle(.secondary)
                ForEach(plan.stale) { line in
                    Text(verbatim: "\(line.row) · \(line.returned)").font(.footnote)
                }
            }
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder private func planFile(_ name: String, path: String?) -> some View {
        if let path {
            Button(name) { model.openSeatFile(path, seatAgentId: seatAgentId) }
        } else {
            Text(name)
        }
    }

    private func progressLine(_ line: SeatProgressLine) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SeatProgressBarView(bar: line.bar)
            Text(line.text).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}
#endif
