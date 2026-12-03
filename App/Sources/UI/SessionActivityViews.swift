import PaseoKit
import SwiftUI

/// The sidebar row's second line: what runs underneath its sessions. Worker counts by state sit on the left and
/// open the worker list; the background task count sits on the right and opens the task list with its Stop
/// buttons. A session waiting on the owner uses the line for the question or permission it is waiting on.
struct SessionRowActivity: View {
    let activity: SessionActivity
    let serverId: String
    /// The sessions whose workers and tasks the line shows: one, or all of a collapsed workspace's.
    let sessionIds: [String]
    /// Lines the text up under the row's title.
    let leading: CGFloat
    /// Opens the row's session; the line's empty space does what the row does.
    let open: () -> Void
    @Environment(AppModel.self) private var model
    @State private var showWorkers = false
    @State private var showTasks = false

    var body: some View {
        HStack(spacing: 10) {
            if let question = activity.question {
                Text(question.isEmpty ? String(localized: "需要输入", bundle: AppBuild.resources)
                                      : String(localized: "需要输入：\(question)", bundle: AppBuild.resources))
                    .foregroundStyle(Theme.dotWarning)
                    .lineLimit(1)
                Spacer(minLength: 0)
            } else {
                if activity.workers.total > 0 {
                    Button { showWorkers.toggle() } label: { WorkerCountsLabel(counts: activity.workers) }
                        .buttonStyle(.plain)
                        .help(WorkerCountsLabel.text(activity.workers))
                        .popover(isPresented: $showWorkers, arrowEdge: .trailing) {
                            if let host = model.host(serverId) {
                                SessionWorkersList(host: host, parentIds: sessionIds) { showWorkers = false }.compactPopover()
                            }
                        }
                }
                Spacer(minLength: 6)
                if activity.backgroundTasks > 0 {
                    Button { showTasks.toggle() } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "terminal")
                            Text(verbatim: "\(activity.backgroundTasks)").monospacedDigit()
                        }
                        .foregroundStyle(Theme.muted)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "\(activity.backgroundTasks) 个后台任务运行中", bundle: AppBuild.resources))
                    .accessibilityLabel(String(localized: "\(activity.backgroundTasks) 个后台任务运行中", bundle: AppBuild.resources))
                    .popover(isPresented: $showTasks, arrowEdge: .trailing) {
                        if let host = model.host(serverId) {
                            BackgroundWorkList(host: host, agentIds: sessionIds).compactPopover()
                        }
                    }
                }
            }
        }
        .font(.ui(size: Theme.base - 2))
        .padding(.leading, leading)
        .padding(.trailing, 12)
        .padding(.bottom, 6)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
    }
}

/// Worker counts by state, each with its status mark, in the sidebar's status order. With nothing to report by
/// state it names the total, so the worker list stays reachable.
struct WorkerCountsLabel: View {
    let counts: SessionChildren.Counts

    var body: some View {
        let segments = Self.segments(counts)
        if segments.isEmpty {
            Text(Self.text(counts)).foregroundStyle(Theme.muted).lineLimit(1)
        } else {
            // A narrow sidebar keeps each state's mark and number and drops the words; the tooltip has them.
            ViewThatFits(in: .horizontal) {
                line(segments.map { ($0.bucket, $0.text) })
                line(segments.map { ($0.bucket, $0.count) })
            }
        }
    }

    private func line(_ segments: [(bucket: StatusBucket, text: String)]) -> some View {
        HStack(spacing: 8) {
            ForEach(segments, id: \.bucket) { segment in
                HStack(spacing: 3) {
                    StatusDot(bucket: segment.bucket)
                    Text(segment.text).foregroundStyle(Theme.muted).fixedSize()
                }
            }
        }
    }

    /// The states with a count, in the sidebar's order: needs input, failed, working, ready to review.
    static func segments(_ counts: SessionChildren.Counts) -> [(bucket: StatusBucket, text: String, count: String)] {
        var out: [(bucket: StatusBucket, text: String, count: String)] = []
        if counts.needsInput > 0 { out.append((.needsInput, String(localized: "\(counts.needsInput) 个需要输入", bundle: AppBuild.resources), "\(counts.needsInput)")) }
        if counts.failed > 0 { out.append((.failed, String(localized: "\(counts.failed) 个失败", bundle: AppBuild.resources), "\(counts.failed)")) }
        if counts.working > 0 { out.append((.running, String(localized: "\(counts.working) 个运行中", bundle: AppBuild.resources), "\(counts.working)")) }
        if counts.review > 0 { out.append((.attention, String(localized: "\(counts.review) 个待查看", bundle: AppBuild.resources), "\(counts.review)")) }
        return out
    }

    static func text(_ counts: SessionChildren.Counts) -> String {
        let segments = segments(counts)
        return segments.isEmpty ? String(localized: "\(counts.total) 个子代理", bundle: AppBuild.resources)
                                : segments.map(\.text).joined(separator: " · ")
    }
}

/// The worker list of one or more sessions on a host: their child sessions as an indented tree, then their provider
/// subagents. Opening a row opens that session; finished ones can be archived together. While the list is on
/// screen it reads the sessions' children in full and follows their provider subagents.
struct SessionWorkersList: View {
    @Environment(AppModel.self) private var model
    let host: HostStore
    let parentIds: [String]
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if finishedCount > 0 {
                Button(action: archiveFinished) {
                    Label("归档已完成的子代理", systemImage: "archivebox")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(descendants, id: \.agent.id) { sub, subHost, depth in
                        HStack(spacing: 0) {
                            if depth > 0 {
                                Image(systemName: "arrow.turn.down.right").font(.ui(size: 10)).foregroundStyle(Theme.muted)
                                    .padding(.leading, 14 + CGFloat(depth - 1) * 16).padding(.trailing, -8)
                            }
                            let name = model.workerName(sub)
                            SubagentRowButton(label: name?.title ?? sub.displayTitle, detail: detail(sub, name: name),
                                              tag: subHost.id == host.id ? nil : subHost.label) {
                                StatusDot(bucket: sub.bucket)
                            } action: {
                                dismiss()
                                model.open(AgentRef(serverId: subHost.id, agentId: sub.id))
                            }
                            .help(name?.tooltip ?? "")
                            Menu {
                                Button("解除父子关系", systemImage: "link") { Task { try? await subHost.detach(sub.id) } }
                                Button("归档", systemImage: "archivebox", role: .destructive) { Task { try? await subHost.archive(sub.id) } }
                            } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }
                                .controlMenuStyle()
                                .accessibilityLabel("更多操作")
                                .padding(.trailing, 10)
                        }
                    }
                    ForEach(providerSubagents, id: \.sub.id) { parentId, sub in
                        SubagentRowButton(label: sub.label, detail: sub.detail) {
                            ProviderSubagentStatusIcon(status: sub.status)
                        } action: {
                            dismiss()
                            model.openProviderSubagent(serverId: host.id, parentAgentId: parentId, subagentId: sub.id)
                        }
                    }
                }
                .padding(.vertical, 6)
            }
            .frame(maxHeight: 420)
        }
        #if os(iOS)
        .frame(width: 340)
        #else
        .frame(width: 400)
        #endif
        .fixedSize(horizontal: false, vertical: true)
        .task(id: host.state == .connected) {
            await withTaskGroup(of: Void.self) { group in
                for id in parentIds {
                    group.addTask { await host.watchChildSessions(id) }
                    group.addTask { await host.watchProviderSubagents(id) }
                }
            }
        }
    }

    /// Every descendant of the sessions, depth first (depth 0 = direct child), on any host, with the host that owns
    /// each: archive and detach go to that host. Children come from each host's directory and from the children
    /// this list reads, which include the workers in background workspaces that the directory leaves out.
    private var descendants: [(agent: Agent, host: HostStore, depth: Int)] {
        let hosts = model.hosts.map { h in
            SessionChildren.HostSessions(serverId: h.id, agents: Array(h.agents.values) + h.childSessions.values.flatMap(\.values),
                                         pendingArchive: h.pendingArchive)
        }
        let byId = Dictionary(model.hosts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return parentIds.flatMap { parentId in
            SessionChildren.descendants(of: parentId, on: host.id, hosts: hosts).compactMap { child in
                byId[child.serverId].map { (child.agent, $0, child.depth) }
            }
        }
    }

    /// A named worker's plan line and what it was asked for, and "running" while it runs.
    private func detail(_ sub: Agent, name: WorkerName?) -> String? {
        let running = sub.status == .running ? String(localized: "运行中", bundle: AppBuild.resources) : nil
        let parts = [running, name?.detail].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var providerSubagents: [(parentId: String, sub: ProviderSubagent)] {
        parentIds.flatMap { id in host.providerSubagents(of: id).map { (id, $0) } }
    }

    private var finishedChildren: [(agent: Agent, host: HostStore)] {
        descendants.filter { $0.depth == 0 && ($0.agent.status == .idle || $0.agent.status == .error) }.map { ($0.agent, $0.host) }
    }

    private var finishedCount: Int {
        providerSubagents.filter(\.sub.isFinished).count + finishedChildren.count
    }

    /// Clears finished provider subagents from the list and archives finished child sessions.
    private func archiveFinished() {
        for id in parentIds { host.hideProviderSubagents(host.providerSubagents(of: id).filter(\.isFinished).map(\.id)) }
        let finished = finishedChildren
        Task { for f in finished { try? await f.host.archive(f.agent.id) } }
        dismiss()
    }
}

/// The composer's worker pill, for a session the sidebar has no row for (a worker opened from a list): it counts the
/// session's workers by state and opens the worker list. A session with a row carries these on the row instead.
struct ComposerWorkerPill: View {
    @Environment(AppModel.self) private var model
    let host: HostStore
    let agentId: String
    @State private var showList = false

    var body: some View {
        if !model.sidebarListsSession(agentId, on: host) {
            let counts = model.workerCounts(of: agentId, on: host)
            if counts.total > 0 {
                Button { showList.toggle() } label: {
                    Chip {
                        Image(systemName: "person.2")
                        WorkerCountsLabel(counts: counts)
                    }
                }
                .buttonStyle(.plain)
                .help(WorkerCountsLabel.text(counts))
                .popover(isPresented: $showList, arrowEdge: .bottom) {
                    SessionWorkersList(host: host, parentIds: [agentId]) { showList = false }.compactPopover()
                }
            }
        }
    }
}

/// The composer's background task pill, for a session the sidebar has no row for; it opens the task list.
struct ComposerBackgroundWorkPill: View {
    @Environment(AppModel.self) private var model
    let host: HostStore
    let agentId: String
    @State private var showList = false

    var body: some View {
        let n = host.backgroundWorkCount(of: agentId)
        if n > 0, !model.sidebarListsSession(agentId, on: host) {
            Button { showList.toggle() } label: {
                Chip {
                    Image(systemName: "terminal")
                    ViewThatFits(in: .horizontal) {
                        Text("\(n) 个后台任务").fixedSize()
                        Text("\(n)").fixedSize()
                    }
                    ProgressView().controlSize(.mini)
                }
            }
            .buttonStyle(.plain)
            .help("\(n) 个后台任务运行中")
            .accessibilityLabel("\(n) 个后台任务运行中")
            .popover(isPresented: $showList, arrowEdge: .bottom) {
                BackgroundWorkList(host: host, agentIds: [agentId]).compactPopover()
            }
        }
    }
}
