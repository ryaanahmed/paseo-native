#if os(iOS)
import PaseoKit
import SwiftUI

struct MobileSeatsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let page = model.seatsPage
        List {
            if let error = page.error {
                Text(error).foregroundStyle(Theme.destructive)
            }
            ForEach(page.cards) { card in
                Section(card.name) {
                    MobileSeatState(card: card)
                    ForEach(card.conversations) { conversation in
                        Button {
                            model.openSeatConversation(conversation.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(conversation.subject)
                                Text(conversation.waitingOn).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    ForEach(card.plans) { plan in
                        MobileSeatPlan(plan: plan, seatAgentId: card.agentId)
                    }
                }
            }
            if page.cards.isEmpty && page.error == nil {
                Text("No seats yet.").foregroundStyle(.secondary)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.pollSeats(force: true) }
        .task { await model.followSeatsPage() }
    }
}

private struct MobileSeatState: View {
    let card: SeatCard
    @Environment(AppModel.self) private var model
    @State private var showingWorkers = false

    var body: some View {
        if card.session != nil {
            Button {
                model.openSeatSession(card)
            } label: {
                Label(card.status, systemImage: "bubble.left")
            }
        } else {
            Text(card.status).foregroundStyle(.secondary)
        }
        if let workers = card.workers, let session = card.session, let host = model.host(session.serverId) {
            Button {
                showingWorkers = true
            } label: {
                Label(workers, systemImage: "person.2")
            }
            .sheet(isPresented: $showingWorkers) {
                SessionWorkersList(host: host, parentIds: [session.agentId]) { showingWorkers = false }
                    .presentationDetents([.medium, .large])
            }
        }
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
