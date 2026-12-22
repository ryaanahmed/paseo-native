import PaseoKit
import SwiftUI

/// Both platforms keep this directory in place while the reader has the keys.
struct WorkshopDirectory: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var workshop = model.seats.workshop
        let page = model.seatsPage
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    Text("Needs you · \(workshop.needsYou.count)").font(.headline)
                    if let error = model.inbox.lastError {
                        Text(error).foregroundStyle(Theme.destructive)
                    }
                    ForEach(workshop.needsYou) { thread in
                        directoryThread(thread)
                    }
                    if !workshop.unread.isEmpty {
                        Text("Unread · \(workshop.unread.count)").font(.headline)
                        ForEach(workshop.unread) { thread in
                            directoryThread(thread)
                        }
                    }

                    Divider()
                    WorkshopInventoryButton()
                    TextField("Search projects", text: $workshop.search)
                        .textFieldStyle(.roundedBorder)
                    Picker("Projects", selection: $workshop.filter) {
                        Text("Active").tag(Workshop.Filter.current)
                        Text("Working").tag(Workshop.Filter.working)
                        Text("Waiting").tag(Workshop.Filter.waiting)
                        Text("Parked").tag(Workshop.Filter.parked)
                        Text("All").tag(Workshop.Filter.all)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    if let error = page.error {
                        Text("Project status may be stale.").font(.headline)
                        Text(error).foregroundStyle(Theme.destructive).textSelection(.enabled)
                    }
                    if !workshop.standing.isEmpty {
                        Text("Standing").font(.headline)
                        ForEach(workshop.standing) { projectRow($0) }
                        Divider()
                        if !workshop.projects.isEmpty { Text("Projects").font(.headline) }
                    }
                    ForEach(workshop.projects) { projectRow($0) }
                    if workshop.projects.isEmpty && workshop.standing.isEmpty && page.error == nil {
                        Text("No matching projects.").foregroundStyle(.secondary)
                    }
                }
                .padding()
            }
            .background { NavListFollower(list: .seats, proxy: proxy) }
        }
    }

    private func projectRow(_ project: WorkshopProject) -> some View {
        let workshop = model.seats.workshop
        return Button {
            model.keyboard.seatRow = project.id
            workshop.select(project.id)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(project.id).font(.headline)
                HStack {
                    Text(project.activity)
                    if project.decisions > 0 {
                        Text("\(project.decisions) for you").foregroundStyle(Theme.accent)
                    }
                }
                if let step = project.step { Text(step).foregroundStyle(.secondary).lineLimit(2) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(workshop.detail?.card.id == project.id ? Theme.selection : .clear,
                    in: RoundedRectangle(cornerRadius: 7))
        .navRow(.seats, id: project.id, cornerRadius: 7, inset: 0)
    }

    private func directoryThread(_ thread: InboxConversation) -> some View {
        WorkshopThread(thread: thread, project: nil)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .navRow(.seats, id: "c:" + thread.id, cornerRadius: 7, inset: 0)
    }
}

private struct WorkshopThread: View {
    let thread: InboxConversation
    let project: String?
    @Environment(AppModel.self) private var model

    var body: some View {
        Button { model.openSeatConversation(thread.id, project: project) } label: {
            VStack(alignment: .leading, spacing: 4) {
                if project == nil || thread.unreadMessageId != nil {
                    HStack {
                        if project == nil { Text(thread.seat) }
                        if thread.unreadMessageId != nil { Text("Unread").bold() }
                    }
                    .font(.caption)
                    .foregroundStyle(Theme.accent)
                }
                Text(thread.subject).font(.headline).lineLimit(2)
                if !thread.snippet.isEmpty { Text(thread.snippet).lineLimit(2).foregroundStyle(.secondary) }
                if let progress = thread.progressLabel { Text(progress).font(.caption) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.inbox.busy)
    }
}

/// Under the project's live sessions, show its other conversations and the
/// run records that can still be inspected after a worker has returned.
struct WorkshopRecords: View {
    let detail: WorkshopDetail
    @Environment(AppModel.self) private var model

    var body: some View {
        if let label = detail.modelLabel { Text(label).font(.caption) }
        if let record = detail.record {
            if record.assignmentState == "active" || record.seat == "Ustad" {
                WorkshopDiscussionButton(target: record)
            }
            if record.pendingAnswers > 0 { Text("Answers to apply · \(record.pendingAnswers)") }
            if record.blockedRows > 0 { Text("Blocked steps · \(record.blockedRows)") }
            if record.heldRows > 0 { Text("Steps on hold · \(record.heldRows)") }
        }
        if let id = detail.card.agentId {
            Text(id).font(.caption.monospaced()).textSelection(.enabled)
        }
        if let id = detail.card.coordinatorSession?.session?.agentId {
            Text(id).font(.caption.monospaced()).textSelection(.enabled)
        }
        ForEach(detail.followUps) { thread in
            WorkshopThread(thread: thread, project: detail.card.id)
        }
        if !detail.withJohn.isEmpty {
            Text("With John").font(.headline)
            ForEach(detail.withJohn) { thread in
                WorkshopThread(thread: thread, project: detail.card.id)
            }
        }
        if !detail.attempts.isEmpty {
            Text("Shagirds").font(.headline)
            ForEach(detail.attempts, id: \.workshopID) { run in
                DisclosureGroup(run.name ?? run.agentId) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(run.agentId).font(.caption.monospaced())
                        if let attempt = run.attemptId { Text(attempt).font(.caption.monospaced()) }
                        if let status = run.status {
                            Text(status)
                        } else {
                            Text("Open")
                        }
                        if let outcome = run.outcome { Text(outcome) }
                        if !run.plan.isEmpty {
                            Button(run.plan) { model.openSeatFile(run.plan, seatAgentId: detail.card.agentId) }
                        }
                        if !run.row.isEmpty { Text(run.row) }
                        if !run.runDirectory.isEmpty {
                            Text(run.runDirectory).font(.caption.monospaced())
                            if run.completedAt != nil {
                                Button("Open handoff") {
                                    model.openSeatFile(run.runDirectory + "/handoff.md", seatAgentId: detail.card.agentId)
                                }
                            }
                        }
                    }
                    .textSelection(.enabled)
                }
            }
        }
        if !detail.history.isEmpty {
            Text("History").font(.headline)
            ForEach(detail.history) { thread in
                WorkshopThread(thread: thread, project: detail.card.id)
            }
        }
    }
}

#if os(macOS)
struct SeatsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let reading = model.inbox.selection != nil
        ZStack {
            VStack(spacing: 0) {
                SeatsHeader()
                PaneDivider(.horizontal)
                HStack(spacing: 0) {
                    WorkshopDirectory().frame(minWidth: 230, idealWidth: 320, maxWidth: 380)
                    Divider()
                    SeatCards().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .opacity(reading ? 0 : 1)
            .disabled(reading)
            .allowsHitTesting(!reading)
            .accessibilityHidden(reading)
            if reading { InboxView(model: model) }
        }
        .background(Theme.surface0)
        .navigationTitle("Karkhana")
        .task { await model.followSeatsPage() }
    }
}

/// The title, the time of the readout and the button that reads again.
private struct SeatsHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            Text("Karkhana").font(.ui(size: 16, weight: .medium))
            Spacer()
            WorkshopDiscussionButton()
            Button("Write", systemImage: "square.and.pencil") {
                model.prepareWorkshopMessage(project: model.seats.workshop.detail?.card.id)
                model.inbox.newMessage()
            }
            .disabled(model.inbox.busy)
            if model.seats.reading { ProgressView().controlSize(.small) }
            if let readAt = model.seatsPage.readAt {
                Text(readAt).font(.ui(size: 11)).foregroundStyle(Theme.muted)
            }
            Button { Task { await model.pollSeats(force: true) } } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.plain).foregroundStyle(Theme.muted)
                .disabled(model.seats.reading)
                .help("Refresh Karkhana")
                .accessibilityLabel("Refresh Karkhana")
        }
        .padding(.horizontal, 20).frame(height: 44)
    }
}

private struct SeatCards: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        #if DEBUG
        let _ = DailyUseBodyCounters.counts?.seatCards += 1
        #endif
        if let detail = model.seats.workshop.detail {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let plan = detail.startablePlan {
                        WorkshopDiscussionButton(target: plan).buttonStyle(.borderedProminent)
                        if let source = plan.plans.first { ParkedPlanSummary(plan: source).id(source.root) }
                    }
                    SeatCardView(card: detail.card)
                    ForEach(detail.card.conversations) { conversation in
                        Button { model.openSeatConversation(conversation.id, project: detail.card.id) } label: {
                            HStack {
                                Text(conversation.subject).lineLimit(2)
                                Spacer()
                                Text(conversation.waitingOn).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    WorkshopRecords(detail: detail)
                }
                .padding()
            }
            .id(detail.card.id)
        }
    }
}

/// The selected project’s sessions and plans.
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
            if !card.plans.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(card.plans) { plan in
                        planLine(plan)
                    }
                }
            }
        }
        .padding(.vertical, 6)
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

    // MARK: Plans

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
