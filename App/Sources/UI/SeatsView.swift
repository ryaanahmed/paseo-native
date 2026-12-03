// The Seats page (Mac only): one block per Strength Architect seat, in the record's order. Each block has the
// seat's state from its session, its bound plans with their counts from the dispatch trail, its workers, its
// open mail and its dispatches off plan. Counts only: nothing is read out of a plan and nothing is scored.

#if os(macOS)
import PaseoKit
import SwiftUI

struct SeatsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Seats").font(.ui(size: 16, weight: .medium))
                Spacer()
                if model.seats.reading { ProgressView().controlSize(.small) }
                if let at = model.seats.readAt {
                    Text("read \(at, format: .dateTime.hour().minute().second())")
                        .font(.ui(size: 11)).foregroundStyle(Theme.muted)
                }
                Button { Task { await model.pollSeats(force: true) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).foregroundStyle(Theme.muted)
                    .disabled(model.seats.reading)
                    .help("Read the seats again")
                    .accessibilityLabel("Read the seats again")
            }
            .padding(.horizontal, 20).frame(height: 44)
            Rectangle().fill(Theme.borderAccent).frame(height: 1)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.seatBlocks) { block in
                        SeatBlockView(block: block)
                        Rectangle().fill(Theme.borderAccent.opacity(0.5)).frame(height: 1)
                    }
                    if model.seatBlocks.isEmpty {
                        Text(model.seats.stateError ?? String(localized: "No seats yet.", bundle: AppBuild.resources))
                            .font(.ui(size: 13)).foregroundStyle(model.seats.stateError == nil ? Theme.muted : Theme.destructive)
                            .textSelection(.enabled)
                            .padding(20)
                    }
                }
                .frame(maxWidth: 980, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Theme.surface0)
    }
}

/// The width of the label column ("Plans", "Workers", …).
private let labelWidth: CGFloat = 72

private struct SeatBlockView: View {
    let block: SeatBlock
    @Environment(AppModel.self) private var model
    @State private var expandedPlans: Set<String> = []
    @State private var showWorkers = false
    @State private var showMail = false
    @State private var showWarnings = false

    var body: some View {
        let session = model.seatSession(block)
        VStack(alignment: .leading, spacing: 8) {
            stateLine(session)
            plansSection
            workersLine(session)
            mailLine
            if let record = block.record, !record.unboundDispatches24h.isEmpty { offPlanLine(record) }
            if let record = block.record, !record.headingWarnings.isEmpty { warningsLine(record) }
            healthLine
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    // MARK: State

    private func stateLine(_ session: (host: HostStore, agent: Agent)?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if let session { StatusDot(bucket: session.agent.bucket) } else { Circle().stroke(Theme.muted).frame(width: 7, height: 7) }
            Button { model.openSeatSession(block) } label: {
                Text(block.name).font(.ui(size: 15, weight: .medium))
            }
            .buttonStyle(.plain)
            .disabled(session == nil)
            .help(session == nil ? String(localized: "No session for this seat on a connected host", bundle: AppBuild.resources)
                                 : String(localized: "Open the seat's session", bundle: AppBuild.resources))
            .frame(minWidth: labelWidth - 17, alignment: .leading)

            if let session {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(activityText(SeatsPage.activity(of: session.agent), now: context.date))
                        .font(.ui(size: 13)).foregroundStyle(Theme.muted)
                }
            } else {
                Text("no session").font(.ui(size: 13)).foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 10)
            if let session { modelText(session).font(.ui(size: 12)).foregroundStyle(Theme.muted).lineLimit(1) }
            Button("Health read") { model.readSeatHealth(block.name) }
                .font(.ui(size: 12))
                .disabled(model.seats.health[block.name] == .starting)
                .help("Start a fresh report worker that reads whether this seat's work is converging on its plans")
        }
    }

    private func activityText(_ activity: SeatActivity, now: Date) -> String {
        switch activity {
        case .running(let start):
            guard let start else { return String(localized: "running", bundle: AppBuild.resources) }
            return String(localized: "running · turn \(SeatsPage.turnLength(since: start, now: now))", bundle: AppBuild.resources)
        case .waitingOnPermission: return String(localized: "stopped on a permission prompt", bundle: AppBuild.resources)
        case .failed: return String(localized: "stopped on an error", bundle: AppBuild.resources)
        case .idle: return String(localized: "idle", bundle: AppBuild.resources)
        }
    }

    private func modelText(_ session: (host: HostStore, agent: Agent)) -> Text {
        let label = SeatsPage.modelLabel(model: session.agent.model, provider: session.agent.provider, providers: session.host.providers)
        let percent = SeatsPage.contextPercent(session.agent)
        switch (label, percent) {
        case let (label?, percent?): return Text("\(label) · \(percent)% context")
        case let (label?, nil): return Text(verbatim: label)
        case let (nil, percent?): return Text("\(percent)% context")
        case (nil, nil): return Text(verbatim: "")
        }
    }

    // MARK: Plans

    @ViewBuilder private var plansSection: some View {
        let error = model.seats.stateError
        if let record = block.record {
            if let error { row(String(localized: "Plans", bundle: AppBuild.resources)) { errorText(error) } }
            if record.plans.isEmpty {
                row(error == nil ? String(localized: "Plans", bundle: AppBuild.resources) : "") {
                    Text("none bound").font(.ui(size: 13)).foregroundStyle(Theme.muted)
                }
            }
            ForEach(Array(record.plans.enumerated()), id: \.element.id) { index, plan in
                row(index == 0 && error == nil ? String(localized: "Plans", bundle: AppBuild.resources) : "") {
                    planRow(plan, number: index + 1)
                }
            }
        } else {
            row(String(localized: "Plans", bundle: AppBuild.resources)) {
                if let error { errorText(error) } else {
                    Text(model.seats.reading ? String(localized: "reading…", bundle: AppBuild.resources) : "")
                        .font(.ui(size: 13)).foregroundStyle(Theme.muted)
                }
            }
        }
    }

    private func errorText(_ error: String) -> some View {
        Text(error).font(.ui(size: 12)).foregroundStyle(Theme.destructive).lineLimit(2).textSelection(.enabled)
    }

    private func planRow(_ plan: SeatPlan, number: Int) -> some View {
        let expanded = expandedPlans.contains(plan.root)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: "\(number)").font(.ui(size: 12)).foregroundStyle(Theme.muted).monospacedDigit()
                    .frame(width: 14, alignment: .trailing)
                Button { model.openSeatPlan(plan, of: block) } label: {
                    Text(SeatsPage.rootName(plan)).font(.ui(size: 13)).lineLimit(1)
                }
                .buttonStyle(.plain)
                .foregroundStyle(plan.openPath == nil ? Theme.muted : Theme.accentBright)
                .disabled(plan.openPath == nil)
                .help(plan.openPath.map { String(localized: "Open \($0) as a file tab", bundle: AppBuild.resources) } ?? plan.root)
                .frame(minWidth: 200, alignment: .leading)

                PlanCounts(plan: plan)
                Spacer(minLength: 4)
                if !plan.topRows72h.isEmpty {
                    Button {
                        if expanded { expandedPlans.remove(plan.root) } else { expandedPlans.insert(plan.root) }
                    } label: {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.ui(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.muted)
                    .help("The rows dispatched most in 72 hours")
                    .accessibilityLabel("Rows dispatched most")
                }
            }
            if !plan.briefNote.isEmpty {
                Text(plan.briefNote).font(.ui(size: 11)).foregroundStyle(Theme.muted).padding(.leading, 22)
            }
            if expanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(plan.topRows72h.enumerated()), id: \.offset) { _, top in
                        HStack(spacing: 8) {
                            Text(verbatim: "\(top.dispatches)").monospacedDigit().frame(width: 30, alignment: .trailing)
                            Text(verbatim: top.row.isEmpty ? "—" : top.row).lineLimit(1)
                            Text((top.plan as NSString).lastPathComponent).foregroundStyle(Theme.muted).lineLimit(1)
                                .help(top.plan)
                        }
                    }
                }
                .font(.ui(size: 12))
                .padding(.leading, 22)
            }
        }
    }

    // MARK: Workers and mail

    private func workersLine(_ session: (host: HostStore, agent: Agent)?) -> some View {
        row(String(localized: "Workers", bundle: AppBuild.resources)) {
            if let session {
                let counts = model.workerCounts(of: session.agent.id, on: session.host)
                if counts.total > 0 {
                    Button { showWorkers.toggle() } label: { WorkerCountsLabel(counts: counts).font(.ui(size: 13)) }
                        .buttonStyle(.plain)
                        .help(WorkerCountsLabel.text(counts))
                        .popover(isPresented: $showWorkers, arrowEdge: .bottom) {
                            SessionWorkersList(host: session.host, parentIds: [session.agent.id],
                                               workerLabels: SeatsPage.workerLabels(block.record?.openRuns ?? [])) {
                                showWorkers = false
                            }
                            .compactPopover()
                        }
                } else {
                    Text("none").font(.ui(size: 13)).foregroundStyle(Theme.muted)
                }
            } else {
                Text(verbatim: "—").font(.ui(size: 13)).foregroundStyle(Theme.muted)
            }
        }
    }

    private var mailLine: some View {
        let mail = SeatsPage.mail(seat: block.name, conversations: model.inbox.list.conversations)
        return VStack(alignment: .leading, spacing: 4) {
            row(String(localized: "Mail", bundle: AppBuild.resources)) {
                if mail.isEmpty {
                    Text("nothing open").font(.ui(size: 13)).foregroundStyle(Theme.muted)
                } else {
                    Button { showMail.toggle() } label: {
                        HStack(spacing: 6) {
                            Text(mailText(mail)).font(.ui(size: 13))
                            Image(systemName: showMail ? "chevron.down" : "chevron.right").font(.ui(size: 9, weight: .semibold))
                                .foregroundStyle(Theme.muted)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            if showMail {
                ForEach(mail.conversations) { c in
                    row("") {
                        Button { model.openSeatConversation(c.id) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: c.state == .waitingOnYou ? "circle.fill" : "circle").font(.ui(size: 6))
                                    .foregroundStyle(c.state == .waitingOnYou ? Theme.accent : Theme.muted)
                                Text(c.subject).font(.ui(size: 13)).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Open in the Inbox")
                    }
                }
            }
        }
    }

    private func mailText(_ mail: SeatMail) -> String {
        var parts: [String] = []
        if !mail.waitingOnYou.isEmpty {
            parts.append(String(localized: "\(mail.waitingOnYou.count) waiting on you", bundle: AppBuild.resources))
        }
        if !mail.waitingOnSeat.isEmpty {
            parts.append(String(localized: "\(mail.waitingOnSeat.count) waiting on \(block.name)", bundle: AppBuild.resources))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Off plan, warnings and the health read

    private func offPlanLine(_ record: SeatRecord) -> some View {
        row(String(localized: "Off plan", bundle: AppBuild.resources)) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(record.unboundDispatches24h, id: \.plan) { u in
                    Text(dispatchesText(u.dispatches, on: (u.plan as NSString).lastPathComponent))
                        .font(.ui(size: 13)).help(u.plan)
                }
            }
        }
    }

    private func warningsLine(_ record: SeatRecord) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Button { showWarnings.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: showWarnings ? "chevron.down" : "chevron.right").font(.ui(size: 9, weight: .semibold))
                    Text("Heading warnings · \(record.headingWarnings.count)")
                }
                .font(.ui(size: 11)).foregroundStyle(Theme.muted)
            }
            .buttonStyle(.plain)
            if showWarnings {
                ForEach(Array(record.headingWarnings.enumerated()), id: \.offset) { _, warning in
                    Text(warning).font(.ui(size: 11)).foregroundStyle(Theme.muted).textSelection(.enabled)
                        .padding(.leading, 15)
                }
            }
        }
        .padding(.leading, labelWidth)
    }

    @ViewBuilder private var healthLine: some View {
        switch model.seats.health[block.name] {
        case .starting:
            row(String(localized: "Health", bundle: AppBuild.resources)) {
                Text("starting…").font(.ui(size: 12)).foregroundStyle(Theme.muted)
            }
        case .started(let started):
            row(String(localized: "Health", bundle: AppBuild.resources)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("started; a message arrives in the Inbox only if it finds something")
                        .font(.ui(size: 12)).foregroundStyle(Theme.muted)
                    // The helper's log, or the run directory when the plugin names one; either opens as a file tab.
                    ForEach([started.log, started.runDirectory].compactMap { $0 }, id: \.self) { path in
                        Button { model.openSeatFile(path, of: block) } label: {
                            Text(path).font(.ui(size: 12)).lineLimit(1).truncationMode(.middle)
                        }
                        .buttonStyle(.plain).foregroundStyle(Theme.accentBright)
                        .help("Open as a file tab")
                    }
                }
            }
        case .failed(let error):
            row(String(localized: "Health", bundle: AppBuild.resources)) { errorText(error) }
        case nil:
            EmptyView()
        }
    }

    /// A line with its label in the left column.
    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(label).font(.ui(size: 12)).foregroundStyle(Theme.muted).frame(width: labelWidth, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }
}

/// "3 dispatches on smith-machine-exercises.md"
private func dispatchesText(_ n: Int, on plan: String) -> String {
    n == 1 ? String(localized: "1 dispatch on \(plan)", bundle: AppBuild.resources)
           : String(localized: "\(n) dispatches on \(plan)", bundle: AppBuild.resources)
}

/// A plan's counts in plain text: dispatches in 24 hours, the last dispatch, returns since the last commit.
private struct PlanCounts: View {
    let plan: SeatPlan

    var body: some View {
        HStack(spacing: 0) {
            Text(String(localized: "\(plan.dispatches24h) in 24h", bundle: AppBuild.resources))
            if let last = plan.lastDispatchAt {
                Text(verbatim: " · ")
                if Calendar.current.isDateInToday(last) {
                    Text("last \(last, format: .dateTime.hour().minute())")
                } else {
                    Text("last \(last, format: .dateTime.day().month(.abbreviated))")
                }
            }
            Text(verbatim: " · ")
            Text(plan.returnsSinceLastCommit == 1
                 ? String(localized: "1 return since its last commit", bundle: AppBuild.resources)
                 : String(localized: "\(plan.returnsSinceLastCommit) returns since its last commit", bundle: AppBuild.resources))
                .help(commitHelp)
        }
        .font(.ui(size: 12)).foregroundStyle(Theme.muted).monospacedDigit().lineLimit(1)
    }

    private var commitHelp: String {
        guard let commit = plan.lastCommit else { return String(localized: "No commit found for this plan", bundle: AppBuild.resources) }
        let when = commit.at.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        return String(localized: "Last commit \(commit.sha) on \(commit.ref), \(when)", bundle: AppBuild.resources)
    }
}
#endif
