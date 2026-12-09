// The Seats page (Mac only): one block per Strength Architect seat, in the readout's order. A block shows the
// seat and what it is doing, its open inbox conversations and its plans, with each plan's progress and the results
// not yet written into it. Every value comes finished from `AppModel.seatsPage`; these views only draw it.

#if os(macOS)
import PaseoKit
import SwiftUI

struct SeatsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            SeatsHeader()
            PaneDivider(.horizontal)
            SeatCards()
        }
        .background(Theme.surface0)
        .task { await model.followSeatsPage() }
    }
}

/// The title, the time of the readout and the button that reads again.
private struct SeatsHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            Text("Seats").font(.ui(size: 16, weight: .medium))
            Spacer()
            if model.seats.reading { ProgressView().controlSize(.small) }
            if let readAt = model.seatsPage.readAt {
                Text(readAt).font(.ui(size: 11)).foregroundStyle(Theme.muted)
            }
            Button { Task { await model.pollSeats(force: true) } } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.plain).foregroundStyle(Theme.muted)
                .disabled(model.seats.reading)
                .help("Read the seats again")
                .accessibilityLabel("Read the seats again")
        }
        .padding(.horizontal, 20).frame(height: 44)
    }
}

/// The blocks, with the last read's error above them.
private struct SeatCards: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        #if DEBUG
        let _ = DailyUseBodyCounters.counts?.seatCards += 1
        #endif
        let page = model.seatsPage
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let error = page.error {
                    Text(error).font(.ui(size: 12)).foregroundStyle(Theme.destructive).lineLimit(3).textSelection(.enabled)
                        .padding(.horizontal, 20).padding(.top, 12)
                }
                ForEach(page.cards) { card in
                    SeatCardView(card: card)
                        .navRow(.seats, id: card.id, cornerRadius: 8, inset: 6)
                    Rectangle().fill(Theme.borderAccent.opacity(0.5)).frame(height: 1)
                }
                if page.cards.isEmpty && page.error == nil {
                    Text("No seats yet.").font(.ui(size: 13)).foregroundStyle(Theme.muted).padding(20)
                }
            }
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background { NavListFollower(list: .seats, proxy: proxy) }
        }
    }
}

/// One seat: its name and state, its open conversations, its plans.
struct SeatCardView: View {
    let card: SeatCard
    @Environment(AppModel.self) private var model
    @State private var showWorkers = false

    var body: some View {
        #if DEBUG
        let _ = DailyUseBodyCounters.counts?.seatCard += 1
        #endif
        VStack(alignment: .leading, spacing: 10) {
            if let coordinator = card.coordinatorSession {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(card.name).font(.ui(size: 15, weight: .medium))
                    workerButton
                    Spacer(minLength: 10)
                    checkButton
                }
                VStack(alignment: .leading, spacing: 4) {
                    sessionButton(card.primarySession)
                    sessionButton(coordinator)
                }
            } else {
                stateLine
            }
            if let error = card.checkError {
                Text("The plan check did not start: \(error)")
                    .font(.ui(size: 12)).foregroundStyle(Theme.destructive).lineLimit(2).textSelection(.enabled)
            }
            if !card.conversations.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(card.conversations) { conversation in
                        conversationLine(conversation)
                    }
                }
            }
            if !card.plans.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(card.plans) { plan in
                        planLine(plan)
                    }
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .confirmationDialog(Text("Run a plan check of \(card.name)?"),
                            isPresented: Binding(get: { card.check == .confirming },
                                                 set: { if !$0 { model.seats.cancelCheck() } }),
                            titleVisibility: .visible) {
            Button("Run plan check now") { model.startSeatCheck(card.name) }
            Button("Cancel", role: .cancel) { model.seats.cancelCheck() }
        } message: {
            Text("A worker reads this seat's plans against its work for several minutes. The result goes to the seat.")
        }
    }

    // MARK: The seat

    private var stateLine: some View {
        let line = card.primarySession
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            SeatStatusMark(bucket: line.bucket)
            Button { model.openSeatSession(line.session) } label: {
                Text(line.title).font(.ui(size: 15, weight: .medium))
            }
            .buttonStyle(.plain)
            .disabled(line.session == nil)
            .help(line.session == nil ? String(localized: "No session for this seat on a connected host", bundle: AppBuild.resources)
                                      : String(localized: "Open the seat's session", bundle: AppBuild.resources))
            Text(line.status).font(.ui(size: 13)).foregroundStyle(Theme.muted).lineLimit(1)
            workerButton
            Spacer(minLength: 10)
            checkButton
        }
    }

    private func sessionButton(_ line: SeatSessionLine) -> some View {
        Button { model.openSeatSession(line.session) } label: {
            SeatSessionLabel(line: line)
                .font(.ui(size: 13))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(line.session == nil)
    }

    @ViewBuilder private var workerButton: some View {
        if let workers = card.workers {
            Text(verbatim: "·").font(.ui(size: 13)).foregroundStyle(Theme.muted)
            Button { showWorkers.toggle() } label: { Text(workers).font(.ui(size: 13)) }
                .buttonStyle(.plain).foregroundStyle(Theme.muted)
                .help("Show the seat's workers")
                .popover(isPresented: $showWorkers, arrowEdge: .bottom) {
                    SeatWorkersList(parents: card.workerParents) { showWorkers = false }.compactPopover()
                }
        }
    }

    @ViewBuilder private var checkButton: some View {
        switch card.check {
        case .ready, .confirming:
            Button("Run plan check now") { model.seats.askToCheck(card.name) }
                .font(.ui(size: 12))
                .help("Starts a worker that reads this seat's plans against its work")
        case .running(let since):
            Button(String(localized: "running since \(since)", bundle: AppBuild.resources)) {}
                .font(.ui(size: 12))
                .disabled(true)
                .help("A plan check of this seat is running; the result goes to the seat")
        }
    }

    // MARK: Conversations and plans

    private func conversationLine(_ conversation: SeatConversationLine) -> some View {
        Button { model.openSeatConversation(conversation.id) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: conversation.waitingOnYou ? "circle.fill" : "circle").font(.ui(size: 6))
                    .foregroundStyle(conversation.waitingOnYou ? Theme.accent : Theme.muted)
                Text(conversation.subject).font(.ui(size: 13)).lineLimit(1)
                Text(conversation.waitingOn).font(.ui(size: 12)).foregroundStyle(Theme.muted).lineLimit(1).fixedSize()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open in the Inbox")
    }

    private func planLine(_ plan: SeatPlanLine) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if let path = plan.namePath {
                    fileLink(plan.name, path: path)
                } else {
                    Text(plan.name).font(.ui(size: 13)).lineLimit(1)
                }
                ForEach(plan.links) { link in
                    fileLink(link.title, path: link.path)
                }
            }
            if let progress = plan.progress {
                SeatPlanProgressView(progress: progress, seatAgentId: card.agentId)
                    .padding(.leading, 14)
            }
            if !plan.stale.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(plan.staleHeading).font(.ui(size: 11)).foregroundStyle(Theme.muted)
                    ForEach(plan.stale) { line in
                        HStack(spacing: 8) {
                            Text(verbatim: line.row).monospacedDigit()
                            Text(line.returned).foregroundStyle(Theme.muted)
                        }
                        .font(.ui(size: 12))
                        .help(line.runDirectory)
                    }
                }
                .padding(.leading, 14)
            }
        }
    }

    private func fileLink(_ title: String, path: String) -> some View {
        Button { model.openSeatFile(path, seatAgentId: card.agentId) } label: {
            Text(title).font(.ui(size: 13)).lineLimit(1)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.accentBright)
        .help(String(localized: "Open \(path) as a file tab", bundle: AppBuild.resources))
    }
}

/// A plan's progress: its bar and counts; when rows landed that the plan does not mark, a warning naming them on
/// hover; and for a plan of several files, each file and its parents still being built, behind a disclosure that
/// starts closed.
///
/// It takes the seat's agent id rather than its whole block, so a change to the seat's status line does not draw it
/// again.
struct SeatPlanProgressView: View {
    let progress: SeatPlanProgress
    /// The seat session whose directory a file's relative path is taken from.
    let seatAgentId: String?
    @Environment(AppModel.self) private var model
    @State private var showsFiles: Bool

    init(progress: SeatPlanProgress, seatAgentId: String?, showsFiles: Bool = false) {
        self.progress = progress
        self.seatAgentId = seatAgentId
        _showsFiles = State(initialValue: showsFiles)
    }

    var body: some View {
        #if DEBUG
        let _ = DailyUseBodyCounters.counts?.seatPlanProgress += 1
        #endif
        VStack(alignment: .leading, spacing: 3) {
            SeatProgressLineView(line: progress.total)
            if let unmarked = progress.unmarked {
                Text(unmarked).font(.ui(size: 12)).foregroundStyle(Theme.destructive)
                    .help(progress.unmarkedRows)
            }
            if let label = progress.filesLabel {
                DisclosureGroup(isExpanded: $showsFiles) {
                    files
                } label: {
                    Text(label).font(.ui(size: 12)).foregroundStyle(Theme.muted)
                }
            }
        }
    }

    /// One grid row per file, each followed by its parents, so the bars line up under each other.
    private var files: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
            ForEach(progress.files) { file in
                GridRow {
                    fileName(file)
                    SeatProgressLineView(line: file.line)
                }
                ForEach(file.parents) { parent in
                    GridRow {
                        Text(verbatim: parent.row).font(.ui(size: 12)).monospacedDigit().lineLimit(1)
                            .padding(.leading, 14)
                        SeatProgressLineView(line: parent.line)
                    }
                }
            }
        }
        .padding(.top, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func fileName(_ file: SeatFileProgressLine) -> some View {
        #if DEBUG
        let _ = DailyUseBodyCounters.counts?.seatProgressRows += 1 + file.parents.count
        #endif
        if let path = file.path {
            Button { model.openSeatFile(path, seatAgentId: seatAgentId) } label: {
                Text(verbatim: file.name).font(.ui(size: 12)).lineLimit(1)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accentBright)
            .help(String(localized: "Open \(path) as a file tab", bundle: AppBuild.resources))
        } else {
            Text(verbatim: file.name).font(.ui(size: 12)).lineLimit(1)
        }
    }
}

/// A bar in five segments (on main, at the gate, built, running, not started) and the counts in words.
private struct SeatProgressLineView: View {
    let line: SeatProgressLine

    var body: some View {
        HStack(spacing: 8) {
            SeatProgressBarView(bar: line.bar)
            Text(line.text).font(.ui(size: 12)).foregroundStyle(Theme.muted).monospacedDigit().lineLimit(1)
        }
    }
}
#endif
