// Live state for one daemon (host): connection with reconnect, owned subscriptions, agents, workspaces,
// open timelines, and the actions the UI performs. SwiftUI observes it directly.
// See docs/protocol/02-messages.md §0–§8 and docs/protocol/01-connection.md §5.

import Foundation
import Observation

public enum ConnectionState: Equatable, Sendable {
    case idle
    case connecting(attempt: Int)
    case connected
    /// Retrying after `delay`; `message` is the last error.
    case waiting(message: String, retryAt: Date)
    /// A sustained outage. Background probes keep this state until recovery.
    case offline(message: String, retryAt: Date)
    case paused
    /// Won't retry on its own (wrong password, incompatible daemon).
    case failed(message: String, needsPassword: Bool)
}

public struct ImageAttachment: Sendable, Identifiable, Hashable {
    public let id = UUID()
    public let data: Data
    public let mimeType: String

    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }

    var json: JSONValue { ["data": .string(data.base64EncodedString()), "mimeType": .string(mimeType)] }
}

public struct AttentionEvent: Sendable {
    public let serverId: String
    public let agentId: String
    public let reason: String
    public let title: String
    public let body: String
    public let shouldNotify: Bool
    public let shouldPush: Bool?
}

/// A lookup observes one session. Empty slots retain observation identity across eviction and reload.
@MainActor
public final class SessionTimelines {
    private var sessions: [String: SessionTimeline] = [:]

    public internal(set) subscript(agentId: String) -> AgentTimeline? {
        get { session(agentId).timeline }
        set { session(agentId).publish(newValue) }
    }

    var count: Int { sessions.values.filter { $0.timeline != nil }.count }

    public func latestTodos(_ agentId: String) -> [TodoItem]? { session(agentId).latestTodos() }
    public func isLoading(_ agentId: String) -> Bool { session(agentId).isLoading }
    public func loadError(_ agentId: String) -> String? { session(agentId).loadError }

    fileprivate func setLoading(_ value: Bool, for agentId: String) {
        let session = session(agentId)
        if session.isLoading != value { session.isLoading = value }
    }

    fileprivate func setLoadError(_ value: String?, for agentId: String) {
        let session = session(agentId)
        if session.loadError != value { session.loadError = value }
    }

    public func backgroundTasks(_ agentId: String, sessionEnded: Bool) -> [AgentBackgroundTask] {
        session(agentId).backgroundTasks(sessionEnded: sessionEnded)
    }

    private func session(_ agentId: String) -> SessionTimeline {
        if let session = sessions[agentId] { return session }
        let session = SessionTimeline()
        sessions[agentId] = session
        return session
    }
}

@MainActor @Observable
private final class SessionTimeline {
    var isLoading = false
    var loadError: String?
    @ObservationIgnored private var snapshot: AgentTimeline?
    private var todosRevision: Int?
    private var backgroundTasksRevision: Int?
    @ObservationIgnored private var todos: [TodoItem]?
    @ObservationIgnored private var cachedBackgroundTasks: (ended: Bool, tasks: [AgentBackgroundTask])?
    @ObservationIgnored private var needsTodoScan = true

    var timeline: AgentTimeline? {
        access(keyPath: \.timeline)
        return snapshot
    }

    func publish(_ value: AgentTimeline?) {
        withMutation(keyPath: \.timeline) { snapshot = value }
        if todosRevision != value?.todosRevision {
            needsTodoScan = true
            todos = nil
            todosRevision = value?.todosRevision
        }
        if backgroundTasksRevision != value?.backgroundTasksRevision {
            cachedBackgroundTasks = nil
            backgroundTasksRevision = value?.backgroundTasksRevision
        }
    }

    func latestTodos() -> [TodoItem]? {
        access(keyPath: \.todosRevision)
        if needsTodoScan {
            for row in (snapshot?.rows ?? []).reversed() {
                if case .todo(let items) = row.item { todos = items; break }
                if case .userMessage = row.item { break }
            }
            needsTodoScan = false
        }
        return todos
    }

    func backgroundTasks(sessionEnded: Bool) -> [AgentBackgroundTask] {
        access(keyPath: \.backgroundTasksRevision)
        if let cachedBackgroundTasks, cachedBackgroundTasks.ended == sessionEnded { return cachedBackgroundTasks.tasks }
        let tasks = snapshot?.backgroundTasks(sessionEnded: sessionEnded) ?? []
        cachedBackgroundTasks = (sessionEnded, tasks)
        return tasks
    }
}

private struct TimelineStreamBatch: Sendable {
    struct Result: Sendable {
        let timeline: AgentTimeline
        let recovery: AgentTimeline.StreamResult?
        let remaining: ArraySlice<JSONValue>
    }

    let id = UUID()
    let timeline: AgentTimeline
    let payloads: [JSONValue]

    func reduce() -> Result {
        var timeline = timeline
        for (index, payload) in payloads.enumerated() {
            let result = timeline.applyStream(payload)
            switch result {
            case .gap: return Result(timeline: timeline, recovery: result, remaining: payloads[index...])
            case .epochChanged: return Result(timeline: timeline, recovery: result, remaining: payloads.dropFirst(index + 1))
            default: continue
            }
        }
        return Result(timeline: timeline, recovery: nil, remaining: [])
    }
}

@MainActor
private final class TimelineLoad {
    let connection: DaemonConnection
    var localEdits: [AgentTimeline.LocalEdit] = []

    init(_ connection: DaemonConnection) { self.connection = connection }
}

/// One session's record, observed apart from the others. `HostStore.agent(_:)` reads it; the store writes it.
@MainActor @Observable
final class ObservedAgent {
    /// Nil once the session has left the store.
    var value: Agent?

    init(_ value: Agent) { self.value = value }
}

@MainActor @Observable
public final class HostStore: Identifiable {
    public nonisolated let id: String
    public private(set) var offer: PairingOffer
    public var label: String
    public private(set) var automaticConnectionPaused: Bool
    public private(set) var reconnectProgress: HostReconnectProgress?
    /// Automatic expiry keeps the last outage for its explanation; a manual pause clears it.
    public var automaticConnectionExpired: Bool { automaticConnectionPaused && reconnectProgress != nil }
    public private(set) var state: ConnectionState = .idle {
        didSet { if state != oldValue { AppLog.shared.record("连接", label + "：" + String(describing: state)) } }
    }
    public private(set) var serverInfo: ServerInfo?
    /// Every foreground session the host holds, by id. Reading it observes every session, so a view that draws one
    /// session reads `agent(_:)` instead. The store writes through `setAgent` and `removeAgent`, which skip a
    /// record that did not change; assigning the whole dictionary compares each entry the same way.
    public internal(set) var agents: [String: Agent] {
        get { agentTable }
        set { replaceAgents(with: newValue) }
    }
    private var agentTable: [String: Agent] = [:]
    /// The ids in `agentTable`. It changes only when a session arrives or leaves, so reading it is how a view that
    /// asked for a session the host does not hold learns that the session arrived.
    private var agentIds: Set<String> = []
    /// One observed value per session in `agentTable`, under the same ids.
    @ObservationIgnored private var observedAgents: [String: ObservedAgent] = [:]
    public internal(set) var workspaces: [String: Workspace] = [:]
    public internal(set) var projects: [String: Project] = [:]
    public let timelines = SessionTimelines()
    public private(set) var providers: [JSONValue] = []
    /// The cwd `providers` was loaded for, so a background recheck reloads the same snapshot.
    @ObservationIgnored var providersCwd: String?
    @ObservationIgnored var lastProviderRecheck: ContinuousClock.Instant?
    /// Host pane state, keyed by cwd or workspace id.
    public internal(set) var checkoutStatus: [String: CheckoutStatus] = [:]
    public internal(set) var diffs: [String: CheckoutDiff] = [:]
    public internal(set) var terminals: [String: [TerminalInfo]] = [:]
    /// Worktree setup state per workspace (only worktrees run setup commands).
    public internal(set) var setupStatus: [String: WorktreeSetup] = [:]
    /// PR/forge state per checkout directory.
    public internal(set) var prStatus: [String: PrStatus] = [:]
    public internal(set) var scripts: [String: [WorkspaceScript]] = [:]
    /// Workspace label catalog (name → color) and daemon config.
    public internal(set) var labels: [WorkspaceLabel] = []
    public internal(set) var daemonConfig: JSONValue?
    /// Provider-internal subagents by parent agent id.
    public internal(set) var providerSubagents: [String: [ProviderSubagent]] = [:]
    /// Child sessions of a watched session, by parent agent id, read with background workspaces included: the
    /// workers a session dispatched. They stay out of `agents`, so worker projects never reach the sidebar.
    /// See HostStore+ChildSessions.swift.
    public internal(set) var childSessions: [String: [String: Agent]] = [:]
    /// Sessions this client asked the daemon to archive and has not yet seen archived.
    public internal(set) var pendingArchive: Set<String> = []
    @ObservationIgnored var childSessionSubscriptions: [String: String] = [:]
    /// Every child session on this host, by child id, in the few fields the sidebar counts. Read once per connection
    /// with background workspaces included and kept current by one subscription. See HostStore+ChildSessions.swift.
    public internal(set) var childSummaries: [String: ChildSessionSummary] = [:]
    @ObservationIgnored var childSummarySubscriptionId: String?
    @ObservationIgnored var childSessionWatchers: [String: Int] = [:]
    /// 正在看的会话的后台任务（官方 background work），按 agent id；见 HostStore+BackgroundWork.swift。
    public internal(set) var backgroundWork: [String: BackgroundWorkState] = [:]
    /// Finished provider subagents the user cleared from the composer pill (this client only, like the official app).
    public internal(set) var hiddenProviderSubagents: Set<String> = []
    /// Timelines of provider subagents open in a tab, keyed "parentAgentId/subagentId".
    public internal(set) var providerSubagentTimelines: [String: AgentTimeline] = [:]
    public internal(set) var providerSubagentTimelineErrors: [String: String] = [:]
    /// Project icons by projectId: image bytes (nil = the project has none) and the revision they belong to.
    public internal(set) var projectIcons: [String: (revision: String?, data: Data?)] = [:]
    /// Plugins installed on the daemon (read-only here).
    public internal(set) var plugins: [PluginInfo] = []

    @ObservationIgnored var fileTransfers: [String: FileTransfer] = [:]
    @ObservationIgnored var terminalSlots: [Int: String] = [:]
    @ObservationIgnored var terminalStreamSubs: [String: String] = [:]
    @ObservationIgnored var terminalSinks: [String: (TerminalEvent) -> Void] = [:]
    @ObservationIgnored var terminalListSubs: [String: String] = [:]
    @ObservationIgnored var diffSubs: [String: (id: String, mode: String)] = [:]
    @ObservationIgnored var binaryTask: Task<Void, Never>?
    @ObservationIgnored let messageImageCache = MessageImageCache()
    @ObservationIgnored var messageImageDirectoryTask: Task<Void, Error>?
    /// Views that show a session's provider subagents (composer pill, subagent tab): parent agent id → view count.
    @ObservationIgnored var providerSubagentWatchers: [String: Int] = [:]
    /// Watched parents whose live timeline launched a subagent (`sub_agent` tool call) during the current turn.
    @ObservationIgnored var providerSubagentLaunches: Set<String> = []
    /// The separate `session.events` subscription that carries only `agent.provider_subagents.update`; nil when off.
    @ObservationIgnored var providerSubagentSubscriptionId: String?
    @ObservationIgnored var providerSubagentReconcile: Task<Void, Never>?
    @ObservationIgnored var providerSubagentReconcileAgain = false
    @ObservationIgnored var heartbeatTicks = 0
    /// Server pushes handled since start, by message type (paseo-probe PASEO_PUSH measures traffic with it).
    @ObservationIgnored public private(set) var pushCounts: [String: Int] = [:]
    /// Sessions that arrived, changed or left in any host's table since launch; an equal record is not a change.
    /// The app's derivation cost log reports it.
    public static private(set) var sessionChangesSinceLaunch = 0

    /// Called for `agent_attention_required`; the app decides whether to show a local notification.
    @ObservationIgnored public var onAttention: (@MainActor (AttentionEvent) -> Void)?
    @ObservationIgnored public var onReconnectStateChange: (@MainActor (Bool, HostReconnectProgress?) -> Void)?
    /// Called with a session the store did not hold before, or whose title changed, in its directory or a parent's
    /// child list. The app names worker sessions from it without scanning every session.
    @ObservationIgnored public var onSessionArrived: (@MainActor (Agent) -> Void)?
    /// Called each time the connection is up and the directory has been read.
    @ObservationIgnored public var onConnected: (@MainActor () -> Void)?

    @ObservationIgnored private let clientId: String
    @ObservationIgnored private let appVersion: String
    @ObservationIgnored var connection: DaemonConnection?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var connectionRun = UUID()
    @ObservationIgnored var reconnectDate: () -> Date = Date.init
    @ObservationIgnored private var waitingToRetry = false
    /// Observe the connection state rather than the socket, which is installed before bootstrap.
    public var isLocalConnection: Bool { state == .connected && connection?.isLocal == true }

    @ObservationIgnored var openConnection: @Sendable (PairingOffer, HelloOptions) async throws -> DaemonConnection = {
        try await DaemonConnection.connect(offer: $0, hello: $1)
    }
    @ObservationIgnored var waitToReconnect: @Sendable (TimeInterval) async throws -> Void = {
        try await Task.sleep(for: .seconds($0))
    }
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var projectListTask: Task<Void, Never>?
    /// Only projects that have kept their directory state since the list request began.
    @ObservationIgnored private var projectsAwaitingEnrichment: Set<String> = []
    @ObservationIgnored private var pluginCatalogTask: Task<Void, Never>?
    @ObservationIgnored private var providerRecheckTask: Task<Void, Never>?
    /// The session directory being read again after the connection dropped pushes; cancelled with the connection.
    @ObservationIgnored private var directoryRereadTask: Task<Void, Never>?
    /// A drop arrived while a re-read was in flight, so one more read follows it.
    @ObservationIgnored private var directoryRereadAgain = false
    @ObservationIgnored private var companionConnectionTask: Task<Void, Error>?
    /// Round trip of a session `ping` RPC to this daemon (relay included), measured every heartbeat (15 s).
    /// nil while not connected or before the first answer.
    public private(set) var latencyMs: Int?
    @ObservationIgnored private var timelineWatchers: [String: Int] = [:]
    private var openAgents: [String] { timelineWatchers.keys.sorted() }
    @ObservationIgnored private var timelineSyncTask: Task<Void, Never>?
    @ObservationIgnored private var timelineInterestRevision = 0
    @ObservationIgnored private var recentTimelines: [String] = []
    @ObservationIgnored private var timelineSubscriptionId: String?
    @ObservationIgnored var subscriptionIds: Set<String> = []
    @ObservationIgnored private var streamBuffer: [String: [JSONValue]] = [:]
    @ObservationIgnored private var catchingUp: [String: TimelineLoad] = [:]
    @ObservationIgnored private var reducingStreams: [String: TimelineStreamBatch] = [:]
    @ObservationIgnored var reduceTimelinePage: @MainActor (AgentTimeline, JSONValue, [AgentTimeline.LocalEdit], SessionOpenPhases.Request?) async -> AgentTimeline = { base, page, edits, open in
        await Task.detached(priority: .userInitiated) {
            let reduced = base.applyingPage(page, after: edits)
            if let open { SessionOpenPhases.reduced(open) }
            return reduced
        }.value
    }
    @ObservationIgnored private var focusedAgentId: String?
    @ObservationIgnored var focusedTerminalId: String?
    @ObservationIgnored private var appVisible = true
    /// Mac 窗口退到别的 App 后面时场景仍是 active；告诉 daemon 的「看得见」要再看是不是最前面的 App。
    @ObservationIgnored private var frontmost = true
    @ObservationIgnored private var visibilityChangedAt = Date()
    @ObservationIgnored private var lastActivityAt = Date()

    public init(offer: PairingOffer, label: String, clientId: String, appVersion: String,
                automaticConnectionPaused: Bool = false, reconnectProgress: HostReconnectProgress? = nil) {
        id = offer.serverId
        self.offer = offer
        self.label = label
        self.clientId = clientId
        self.appVersion = appVersion
        self.automaticConnectionPaused = automaticConnectionPaused
        self.reconnectProgress = reconnectProgress
        if automaticConnectionPaused { state = .paused }
    }

    // MARK: Lifecycle

    public func start() {
        start(preserveOutageBudget: false)
    }

    private func start(preserveOutageBudget: Bool) {
        guard runTask == nil, !automaticConnectionPaused else { return }
        if case .failed = state { return }
        let run = UUID()
        connectionRun = run
        runTask = Task { await runLoop(run: run, preserveOutageBudgetOnFirstAttempt: preserveOutageBudget) }
    }

    public func stop() {
        connectionRun = UUID()
        waitingToRetry = false
        timelineSyncTask?.cancel()
        timelineSyncTask = nil
        runTask?.cancel()
        runTask = nil
        heartbeatTask?.cancel()
        binaryTask?.cancel()
        cancelPostConnectReads()
        cancelDirectoryReread()
        latencyMs = nil
        let c = connection
        connection = nil
        for agentId in Array(reducingStreams.keys) { finishReducingStream(agentId) }
        subscriptionIds.removeAll()
        timelineSubscriptionId = nil
        providerSubagentSubscriptionId = nil
        childSessionSubscriptions.removeAll()
        childSummarySubscriptionId = nil
        Task { await c?.close() }
        state = automaticConnectionPaused ? .paused : .idle
    }

    /// Pausing also cancels a handshake or a scheduled retry. Foreground and watch
    /// recovery must not silently resume a host the user deliberately paused.
    public func setAutomaticConnectionPaused(_ paused: Bool) {
        guard paused != automaticConnectionPaused else { return }
        automaticConnectionPaused = paused
        reconnectProgress = nil
        stop()
        onReconnectStateChange?(paused, nil)
        if !paused { start() }
    }

    public func updatePassword(_ password: String?) {
        offer.password = password
        stop()
        if !automaticConnectionPaused { updateReconnectProgress(nil) }
        start()
    }

    /// Explicit user retry; automatic foreground recovery preserves the backoff.
    public func reconnectNow() {
        guard !automaticConnectionPaused else { return }
        if case .connected = state { return }
        stop()
        updateReconnectProgress(nil)
        start()
    }

    private func updateReconnectProgress(_ progress: HostReconnectProgress?) {
        guard reconnectProgress != progress else { return }
        reconnectProgress = progress
        onReconnectStateChange?(automaticConnectionPaused, progress)
    }

    /// Expiry is decided only after a real attempt fails, so time spent asleep, suspended or
    /// quit never pauses a host that came back online in the meantime.
    private func pauseExpiredReconnect(_ progress: HostReconnectProgress) {
        automaticConnectionPaused = true
        reconnectProgress = progress
        stop()
        onReconnectStateChange?(true, progress)
    }

    /// Foreground and watch requests try a waiting host now without resetting its outage
    /// budget. `force == false` leaves the short frequent-phase waits alone.
    private func retrySoonPreservingBackoff(force: Bool) {
        guard !automaticConnectionPaused else { return }
        switch state {
        case .idle: start(); return
        case .waiting(_, let retryAt), .offline(_, let retryAt):
            guard waitingToRetry, force || retryAt.timeIntervalSince(reconnectDate()) > 30 else { return }
        default: return
        }
        restartRetryWait(preserveOutageBudget: false)
    }

    /// A usable path can lift a pending wait, but does not interrupt a handshake or the expiry attempt.
    public func networkPathBecameUsable() {
        guard waitingToRetry, !automaticConnectionPaused,
              let progress = reconnectProgress, reconnectDate() < progress.expiresAt else { return }
        restartRetryWait(preserveOutageBudget: true)
    }

    private func restartRetryWait(preserveOutageBudget: Bool) {
        waitingToRetry = false
        runTask?.cancel()
        runTask = nil
        start(preserveOutageBudget: preserveOutageBudget)
    }

    private func showReconnectWait(_ progress: HostReconnectProgress, message: String) {
        state = progress.failures < 3 ? .waiting(message: message, retryAt: progress.retryAt)
            : .offline(message: message, retryAt: progress.retryAt)
    }

    /// A suspended iPhone can retain `.connected` after its socket has died. Probe the socket
    /// before serving the watch, and share recovery between simultaneous companion reads.
    public func prepareForCompanionRequest() async throws {
        guard !automaticConnectionPaused else {
            throw ActionError.rejected(String(localized: "已暂停自动连接，请先在机器设置中恢复。", bundle: .module))
        }
        if let task = companionConnectionTask { return try await task.value }
        let task = Task { try await recoverCompanionConnection() }
        companionConnectionTask = task
        defer { companionConnectionTask = nil }
        try await task.value
    }

    private func recoverCompanionConnection() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        if state == .connected, let c = connection {
            do {
                _ = try await c.request("ping", ["clientSentAt": .number((Date().timeIntervalSince1970 * 1000).rounded())], timeout: .seconds(2))
                if connection === c, !(await c.isClosed) { return }
            } catch {
                if error is CancellationError { throw error }
            }
            // Closing this exact socket lets its existing run loop rebuild subscriptions.
            // Do not tear down a replacement that another task has already established.
            if connection === c { await c.close() }
        }
        retrySoonPreservingBackoff(force: true)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if automaticConnectionPaused { throw ActionError.notConnected }
            if state == .connected, let c = connection, !(await c.isClosed) { return }
            if case .failed(let message, _) = state { throw ActionError.rejected(message) }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw DaemonConnectionError.timeout("companion connection")
    }

    /// Retrying a read is safe after a transport loss; RPC/auth failures are not transport losses.
    public nonisolated static func isConnectionLoss(_ error: any Error) -> Bool {
        if case DaemonConnectionError.closed = error { return true }
        if case ActionError.notConnected = error { return true }
        let value = error as NSError
        return value.domain == NSURLErrorDomain || value.domain == NSPOSIXErrorDomain
    }

    private static let unobservedOutageThreshold: TimeInterval = 30 * 60

    private func runLoop(run: UUID, preserveOutageBudgetOnFirstAttempt: Bool) async {
        defer { if connectionRun == run { runTask = nil } }
        var lastFailure = String(localized: "连接断开，正在重连", bundle: .module)
        // Launch and other explicit starts probe immediately, even with a saved retry date.
        var firstAttempt = true
        while !Task.isCancelled, connectionRun == run {
            let preserveOutageBudget = firstAttempt && preserveOutageBudgetOnFirstAttempt
            if let progress = reconnectProgress {
                showReconnectWait(progress, message: lastFailure)
                // Cap a single wait so a clock moved backwards cannot stall retries for hours.
                let delay = min(min(progress.retryAt, progress.expiresAt).timeIntervalSince(reconnectDate()),
                                HostReconnectProgress.slowRetryInterval)
                if !firstAttempt, delay > 0 {
                    waitingToRetry = true
                    do { try await waitToReconnect(delay) } catch {
                        if connectionRun == run { waitingToRetry = false }
                        return
                    }
                    guard !Task.isCancelled, connectionRun == run else { return }
                    waitingToRetry = false
                }
            }
            firstAttempt = false
            let failures = reconnectProgress?.failures ?? 0
            // Three consecutive failures establish a sustained outage. Do not
            // flash a spinner/yellow status for each later background probe.
            if failures < 3 { state = .connecting(attempt: failures) }
            var opened: DaemonConnection?
            var failureStartedAt: Date? = reconnectDate()
            var failure: any Error = DaemonConnectionError.closed("stream ended")
            do {
                let c = try await openConnection(offer, HelloOptions(
                    clientId: clientId, password: offer.password, appVersion: appVersion, capabilities: Self.capabilities))
                opened = c
                guard !Task.isCancelled, connectionRun == run else { await c.close(); return }
                connection = c
                await c.batchTimelineEvents()
                serverInfo = await c.serverInfo
                try await bootstrap(c)
                guard !Task.isCancelled, connectionRun == run, connection === c else { await c.close(); return }
                updateReconnectProgress(nil)
                failureStartedAt = nil
                state = .connected
                onConnected?()
                loadProjectList(c)
                schedulePluginCatalogRead()
                scheduleProviderRecheck(loadSnapshot: true)
                scheduleTimelineSync()
                startHeartbeat()
                for await message in c.events {
                    guard !Task.isCancelled, connectionRun == run, connection === c else { break }
                    if let payloads = message.arrayValue {
                        await handleTimelineEvents(payloads)
                    } else if let barrier = message.stringValue {
                        await c.acknowledgeTimelineBarrier(barrier)
                    } else if message == DaemonConnection.droppedPushesMarker {
                        // Acknowledged before the read, so a drop after this point queues another marker.
                        await c.acknowledgeDroppedPushes()
                        rereadDirectoryAfterDrop(c)
                    } else {
                        await handle(message, connection: c)
                    }
                }
            } catch { failure = error }
            // Bootstrap can fail after a socket has opened. Release that socket
            // before retrying, and never let an obsolete run clear a newer one.
            if let c = opened {
                if connection === c {
                    heartbeatTask?.cancel()
                    cancelPostConnectReads()
                    cancelDirectoryReread()
                    timelineSyncTask?.cancel()
                    timelineSyncTask = nil
                    binaryTask?.cancel()
                    latencyMs = nil
                    connection = nil
                    subscriptionIds.removeAll()
                    timelineSubscriptionId = nil
                    providerSubagentSubscriptionId = nil
                    childSessionSubscriptions.removeAll()
                    childSummarySubscriptionId = nil
                }
                await c.close()
            }
            guard !Task.isCancelled, connectionRun == run else { return }
            if let error = failure as? DaemonConnectionError, error.isAuthFailure {
                updateReconnectProgress(nil)
                state = .failed(message: error.description, needsPassword: true)
                return
            }
            if let error = failure as? SecureChannelError, error.closeCode == 4002 {
                updateReconnectProgress(nil)
                state = .failed(message: String(localized: "daemon 太旧或握手被拒：\(error.description)", bundle: .module), needsPassword: false)
                return
            }
            let now = reconnectDate()
            var startedAt = reconnectProgress?.startedAt ?? failureStartedAt ?? now
            var failureCount = (reconnectProgress?.failures ?? 0) + 1
            // A retry far later than scheduled means this client was not running (sleep,
            // suspension, quit). That gap is not an observed outage: restart the budget.
            if !preserveOutageBudget, let previous = reconnectProgress,
               now.timeIntervalSince(previous.retryAt) > Self.unobservedOutageThreshold {
                startedAt = failureStartedAt ?? now
                failureCount = 1
            }
            let progress = HostReconnectProgress.afterFailure(startedAt: startedAt, failures: failureCount, now: now)
            lastFailure = "\(failure)"
            if now >= progress.expiresAt { pauseExpiredReconnect(progress); return }
            updateReconnectProgress(progress)
        }
    }

    public static let capabilities: [String: JSONValue] = [
        "hello_rejection": true,
        "owned_subscriptions": true,
        "explicit_event_subscriptions": true,
        "selective_agent_timeline": true,
        "timeline_replacement_invalidation": true,
        "timeline_notifications": true,
        "reasoning_merge_enum": true,
        "all_providers": true,
        "custom_mode_icons": true,
        "project_updates": true,
        "terminal_reflowable_snapshot": true,
        "provider_subagents": true,
        "projected_subagent_timeline": true,
        "plugin_timeline_items": true,
        "binary_chunking_v1": true,
    ]

    /// Subscriptions belong to the physical socket: rebuild them all on every connect.
    private func bootstrap(_ c: DaemonConnection) async throws {
        // Binary frames in arrival order (terminal output must not be reordered).
        let (stream, sink) = AsyncStream.makeStream(of: Data.self)
        await c.setBinaryHandler { sink.yield($0) }
        binaryTask?.cancel()
        binaryTask = Task { for await frame in stream { self.handleBinary(frame) } }
        resetHostPaneStreams()
        providerSubagentSubscriptionId = nil
        // `agent.provider_subagents.update` is not here: the daemon sends it for every step of every subagent on the
        // host (~0.9 KB/s with a few running). A separate subscription carries it only while a watched session
        // has live subagents; see HostStore+HostPane.swift "Provider subagent pushes".
        let events = try await c.request("session.events.set_subscription.request", [
            "events": .array(["agent_permission_request", "agent_permission_resolved", "agent_attention_required", "project.update",
                       "checkout_status_update", "script_status_update", "terminal_attention_required", "workspace_setup_progress",
                       "status.daemon_config_changed",
                       "status.plugin_catalog_changed",
                       // Model lists arrive after the daemon finishes probing providers; without this the composer
                       // kept showing raw model ids ("claude-opus-5-5") from an early, model-less snapshot.
                       "providers_snapshot_update"] + backgroundWorkEvents),
            "notifications": true,
        ])
        track(events)
        let workspacePages = try await directoryPages(c, request: "fetch_workspaces_request", sort: "activity_at")
        let agentPages = try await directoryPages(c, request: "fetch_agents_request", sort: "updated_at",
                                                  filter: Self.agentDirectoryFilter, activeOnly: true)
        // The sidebar's label choices and the composer's launch profiles need their snapshots at readiness.
        if serverInfo?.hasFeature("workspaceLabels") == true,
           let lr = try? await c.request("workspace.label.list.request", ["subscribe": [:]]) {
            guard connection === c, !Task.isCancelled else { throw CancellationError() }
            track(lr)
            labels = (lr["payload"]?["labels"]?.arrayValue ?? []).compactMap(WorkspaceLabel.init)
        }
        let config = try? await c.request("get_daemon_config_request")
        guard connection === c, !Task.isCancelled else { throw CancellationError() }
        if let config { daemonConfig = config["payload"]?["config"] }

        // A project in project.list may only have background workspaces. Foreground membership
        // comes from the workspace directory and its explicit list of empty projects.
        workspaces = [:]
        projects = [:]
        for page in workspacePages {
            for entry in page["emptyProjects"]?.arrayValue ?? [] {
                if let project = Project(entry) { projects[project.id] = project }
            }
            for entry in page["entries"]?.arrayValue ?? [] {
                if let workspace = Workspace(entry) { acceptWorkspace(workspace) }
            }
        }
        let nextAgents = Self.directoryAgents(agentPages)
        let previousAgents = agents
        agents = nextAgents
        for agent in nextAgents.values { noteSessionArrived(agent, previous: previousAgents[agent.id]) }
        Task { await loadRecentIdleProviderSubagents() }
        Task { await loadChildSummaries(c) }

        // 时间线在进入 connected 后独立补齐，不阻塞全局状态和通知的事件消费。
    }

    private func loadProjectList(_ c: DaemonConnection) {
        projectsAwaitingEnrichment = Set(projects.keys)
        projectListTask = Task {
            defer {
                if connection === c {
                    projectsAwaitingEnrichment.removeAll()
                    projectListTask = nil
                }
            }
            guard let reply = try? await c.request("project.list.request"),
                  connection === c, !Task.isCancelled else { return }
            var enriched = projects
            for entry in reply["payload"]?["projects"]?.arrayValue ?? [] {
                if let project = Project(entry), projectsAwaitingEnrichment.contains(project.id) {
                    enriched[project.id] = project
                }
            }
            projects = enriched
        }
    }

    func schedulePluginCatalogRead() {
        guard state == .connected, let c = connection else { return }
        pluginCatalogTask?.cancel()
        pluginCatalogTask = Task {
            guard let reply = try? await c.request("plugin.list.request"),
                  connection === c, !Task.isCancelled else { return }
            plugins = (reply["payload"]?["plugins"]?.arrayValue ?? []).compactMap(PluginInfo.init)
        }
    }

    private func scheduleProviderRecheck(loadSnapshot: Bool = false) {
        guard state == .connected, let c = connection, providerRecheckTask == nil else { return }
        providerRecheckTask = Task {
            defer { if connection === c { providerRecheckTask = nil } }
            // The host-wide snapshot supplies model display names even when no picker is open.
            if loadSnapshot { await loadProviders(cwd: nil) }
            guard connection === c, !Task.isCancelled else { return }
            await recheckUnavailableProviders()
        }
    }

    private func cancelPostConnectReads() {
        projectListTask?.cancel()
        projectListTask = nil
        projectsAwaitingEnrichment.removeAll()
        pluginCatalogTask?.cancel()
        pluginCatalogTask = nil
        providerRecheckTask?.cancel()
        providerRecheckTask = nil
    }

    /// Every page of a directory. `subscribe` asks for its pushes with the first page, as the connect does; a
    /// re-read already holds the subscription and passes false.
    private func directoryPages(_ c: DaemonConnection, request: String, sort: String,
                                filter: [String: JSONValue] = ["includeBackground": false], activeOnly: Bool = false,
                                subscribe: Bool = true) async throws -> [JSONValue] {
        var params: [String: JSONValue] = [
            "filter": .object(filter),
            "sort": [["key": .string(sort), "direction": "desc"]],
            "page": ["limit": 200],
        ]
        if subscribe { params["subscribe"] = [:] }
        if activeOnly { params["scope"] = "active" }
        var pages: [JSONValue] = []
        var cursors: Set<String> = []
        while true {
            let response = try await c.request(request, params)
            guard connection === c, !Task.isCancelled else { throw CancellationError() }
            try check(response)
            if subscribe { track(response) }
            let payload = response["payload"] ?? [:]
            pages.append(payload)
            let pageInfo = payload["pageInfo"]
            guard pageInfo?["hasMore"]?.boolValue == true else { return pages }
            guard let cursor = pageInfo?["nextCursor"]?.stringValue, !cursor.isEmpty, cursors.insert(cursor).inserted else {
                throw ActionError.rejected(String(localized: "目录分页游标无效", bundle: .module))
            }
            params["page"] = ["limit": 200, "cursor": .string(cursor)]
            params["subscribe"] = nil
        }
    }

    static let agentDirectoryFilter: [String: JSONValue] = ["includeArchived": false, "includeBackground": false]

    /// The foreground, unarchived sessions in the directory's pages, by id.
    static func directoryAgents(_ pages: [JSONValue]) -> [String: Agent] {
        var agents: [String: Agent] = [:]
        for page in pages {
            for entry in page["entries"]?.arrayValue ?? [] {
                if let agent = Agent(entry["agent"] ?? entry), !agent.isBackground, agent.archivedAt == nil {
                    agents[agent.id] = agent
                }
            }
        }
        return agents
    }

    /// The connection dropped pushes while this store fell behind, and an `agent_update` among them would leave its
    /// session stale until its next push. The session directory is read again once; a drop noted while that read
    /// runs makes one more read after it. Workspaces and child lists are not read again.
    private func rereadDirectoryAfterDrop(_ c: DaemonConnection) {
        guard directoryRereadTask == nil else {
            directoryRereadAgain = true
            return
        }
        directoryRereadTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                directoryRereadAgain = false
                await rereadDirectory(c)
            } while directoryRereadAgain && connection === c && !Task.isCancelled
            // A cancelled read was already cleared, and a newer one may have replaced it.
            if !Task.isCancelled { directoryRereadTask = nil }
        }
    }

    private func cancelDirectoryReread() {
        directoryRereadTask?.cancel()
        directoryRereadTask = nil
        directoryRereadAgain = false
    }

    private func rereadDirectory(_ c: DaemonConnection) async {
        let heldBeforeRead = Set(agents.keys)
        guard let pages = try? await directoryPages(c, request: "fetch_agents_request", sort: "updated_at",
                                                    filter: Self.agentDirectoryFilter, activeOnly: true, subscribe: false),
              connection === c, !Task.isCancelled else { return }
        let fetched = Self.directoryAgents(pages)
        let previous = agents
        agents = Self.directoryAfterReread(current: previous, fetched: fetched, heldBeforeRead: heldBeforeRead)
        for agent in fetched.values { noteSessionArrived(agent, previous: previous[agent.id]) }
    }

    /// The directory after a re-read. Each fetched session replaces the held one unless the held one is newer (a
    /// push handled while the read was in flight). A session held before the read that the daemon no longer
    /// lists is removed; one that arrived during the read stays.
    static func directoryAfterReread(current: [String: Agent], fetched: [String: Agent],
                                     heldBeforeRead: Set<String>) -> [String: Agent] {
        var next = current
        for (id, agent) in fetched {
            if let heldAt = current[id]?.updatedAt, let fetchedAt = agent.updatedAt, heldAt > fetchedAt { continue }
            next[id] = agent
        }
        for id in heldBeforeRead where fetched[id] == nil { next[id] = nil }
        return next
    }

    private func acceptWorkspace(_ workspace: Workspace) {
        guard !workspace.isBackground else { return }
        workspaces[workspace.id] = workspace
        if let project = Project(workspace.raw), projects[project.id] == nil { setDirectoryProject(project, id: project.id) }
    }

    private func removeWorkspaceFromDirectory(_ id: String) {
        guard let workspace = workspaces.removeValue(forKey: id) else { return }
        if !workspaces.values.contains(where: { $0.projectId == workspace.projectId }) {
            setDirectoryProject(nil, id: workspace.projectId)
        }
    }

    private func setDirectoryProject(_ project: Project?, id: String) {
        projectsAwaitingEnrichment.remove(id)
        if projects[id] != project { projects[id] = project }
    }

    // Exact reads can return workers even while discovery excludes them. Only enrich a
    // directory entry or add a foreground agent whose workspace is already visible.
    func acceptAgentSnapshot(_ agent: Agent) {
        guard !agent.isBackground, agent.archivedAt == nil else { return }
        if agents[agent.id] != nil || agent.workspaceId.flatMap({ workspaces[$0] }) != nil {
            let previous = agents[agent.id]
            setAgent(agent)
            noteSessionArrived(agent, previous: previous)
        }
    }

    /// Several snapshots, each accepted as `acceptAgentSnapshot` accepts one, and written in one change.
    func acceptAgentSnapshots(_ snapshots: [Agent]) {
        var next = agentTable
        var accepted: [(agent: Agent, previous: Agent?)] = []
        for agent in snapshots where !agent.isBackground && agent.archivedAt == nil {
            guard next[agent.id] != nil || agent.workspaceId.flatMap({ workspaces[$0] }) != nil else { continue }
            accepted.append((agent, next[agent.id]))
            next[agent.id] = agent
        }
        replaceAgents(with: next)
        for (agent, previous) in accepted { noteSessionArrived(agent, previous: previous) }
    }

    /// Passes a session to `onSessionArrived` when it is new to the store or its title changed. One comparison per
    /// update; nothing is scanned.
    func noteSessionArrived(_ agent: Agent, previous: Agent?) {
        if let previous, previous.title == agent.title { return }
        onSessionArrived?(agent)
    }

    func track(_ response: JSONValue) {
        if let id = response["payload"]?["subscriptionId"]?.stringValue { subscriptionIds.insert(id) }
    }

    // MARK: Sessions

    /// One session, observed on its own: a view that reads it here is redrawn when this session changes or leaves,
    /// and not when any other session does. A session the host does not hold reads as nil and observes only which
    /// sessions the host holds, so the view learns when it arrives.
    public func agent(_ id: String) -> Agent? {
        guard let observed = observedAgents[id] else {
            _ = agentIds
            return nil
        }
        return observed.value
    }

    /// Stores a session's record. An equal record writes nothing, so it notifies no view.
    func setAgent(_ agent: Agent) {
        if agentTable[agent.id] == agent { return }
        Self.sessionChangesSinceLaunch += 1
        agentTable[agent.id] = agent
        if let observed = observedAgents[agent.id] {
            observed.value = agent
        } else {
            observedAgents[agent.id] = ObservedAgent(agent)
            agentIds.insert(agent.id)
        }
    }

    /// Drops a session. Its observed value reads nil first, so a view that drew it reads again.
    func removeAgent(_ id: String) {
        guard agentTable[id] != nil else { return }
        Self.sessionChangesSinceLaunch += 1
        agentTable[id] = nil
        observedAgents.removeValue(forKey: id)?.value = nil
        agentIds.remove(id)
    }

    /// Makes the held sessions exactly `next`. Only the sessions that arrived, changed or left are written, so a
    /// directory read that brings back what the store holds notifies nothing. One comparison per session.
    ///
    /// The table and the id set are built aside and each written once, so a directory page, a re-read or a batch of
    /// refreshed sessions notifies a whole-table reader once however many sessions it changes. Each changed
    /// session's own value is written as it is compared; only that session's readers see it.
    private func replaceAgents(with next: [String: Agent]) {
        var table = agentTable
        var ids = agentIds
        var changed = false

        // Sessions that left.
        for id in agentTable.keys where next[id] == nil {
            changed = true
            Self.sessionChangesSinceLaunch += 1
            table[id] = nil
            ids.remove(id)
            observedAgents.removeValue(forKey: id)?.value = nil
        }

        // Sessions that arrived or changed.
        for agent in next.values where agentTable[agent.id] != agent {
            changed = true
            Self.sessionChangesSinceLaunch += 1
            table[agent.id] = agent
            if let observed = observedAgents[agent.id] {
                observed.value = agent
            } else {
                observedAgents[agent.id] = ObservedAgent(agent)
                ids.insert(agent.id)
            }
        }

        guard changed else { return }
        agentTable = table
        if ids != agentIds { agentIds = ids }
    }

    // MARK: Push handling

    private func handle(_ m: JSONValue, connection c: DaemonConnection) async {
        guard let type = m["type"]?.stringValue else { return }
        pushCounts[type, default: 0] += 1
        let p = m["payload"] ?? .null
        if type == "terminals_changed", let ws = p["workspaceId"]?.stringValue, terminalListSubs[ws] != nil,
           let sub = p["subscriptionId"]?.stringValue {
            // The reply to subscribe_terminals_request is the first terminals_changed: adopt its subscription.
            terminalListSubs[ws] = sub
            subscriptionIds.insert(sub)
        }
        if let sub = p["subscriptionId"]?.stringValue, !subscriptionIds.contains(sub), sub != timelineSubscriptionId,
           !terminalStreamSubs.values.contains(sub) { return }
        switch type {
        case "agent_update" where childSessionParent(forSubscription: p["subscriptionId"]?.stringValue) != nil:
            applyChildSessionUpdate(p)
        case "agent_update" where childSummarySubscriptionId != nil && p["subscriptionId"]?.stringValue == childSummarySubscriptionId:
            applyChildSummaryUpdate(p)
        case "agent_update":
            if let id = p["agentId"]?.stringValue ?? p["agent"]?["id"]?.stringValue, p["kind"]?.stringValue == "remove" || p["agent"]?["archivedAt"]?.dateValue != nil {
                pendingArchive.remove(id)
            }
            if p["kind"]?.stringValue == "remove" {
                if let id = p["agentId"]?.stringValue { removeAgent(id) }
            } else if let a = p["agent"].flatMap(Agent.init) {
                let previous = agents[a.id]
                let wasRunning = previous?.status == .running
                let kept = !a.isBackground && a.archivedAt == nil
                if kept { setAgent(a) } else { removeAgent(a.id) }
                if kept { noteSessionArrived(a, previous: previous) }
                if wasRunning, a.status != .running { providerSubagentTurnEnded(a.id) }
            }
        case "workspace_update":
            if p["kind"]?.stringValue == "remove" {
                if let id = p["id"]?.stringValue { removeWorkspaceFromDirectory(id) }
                if let project = p["emptyProject"].flatMap(Project.init) { setDirectoryProject(project, id: project.id) }
                if let id = p["removedProjectId"]?.stringValue { setDirectoryProject(nil, id: id) }
            } else if let w = p["workspace"].flatMap(Workspace.init) {
                acceptWorkspace(w)
            }
        case "providers_snapshot_update":
            // Full entries (we do not advertise the compact snapshot capability).
            if let entries = p["entries"]?.arrayValue, !entries.isEmpty { providers = entries }
        case "project.update":
            if p["kind"]?.stringValue == "remove" {
                if let id = p["projectId"]?.stringValue { setDirectoryProject(nil, id: id) }
            } else if let pr = p["project"].flatMap(Project.init) {
                // The update takes precedence even while its foreground visibility is being checked.
                projectsAwaitingEnrichment.remove(pr.id)
                if workspaces.values.contains(where: { $0.projectId == pr.id }) {
                    setDirectoryProject(pr, id: pr.id)
                } else {
                    // Project upserts also carry worker-only parents. Ask the foreground directory
                    // whether this project is visible, including newly registered empty projects.
                    let response = try? await c.request("fetch_workspaces_request", [
                        "filter": ["projectId": .string(pr.id), "includeBackground": false],
                        "page": ["limit": 1],
                    ], timeout: .seconds(10))
                    guard connection === c, !Task.isCancelled, let payload = response?["payload"] else { return }
                    let visible = !(payload["entries"]?.arrayValue ?? []).isEmpty
                        || (payload["emptyProjects"]?.arrayValue ?? []).contains { $0["projectId"]?.stringValue == pr.id }
                    setDirectoryProject(visible ? pr : nil, id: pr.id)
                }
            }
        case "agent_stream":
            await handleTimelineEvents([p], countPushes: false)
        case "agent.timeline.replacement":
            if let agentId = p["agentId"]?.stringValue { reloadTimeline(agentId) }
        case "agent_permission_request", "agent_permission_resolved":
            // The agent snapshot's pendingPermissions is authoritative; refresh it.
            if let agentId = p["agentId"]?.stringValue { refreshAgent(agentId) }
        case "agent.background_work.update":
            applyBackgroundWorkUpdate(p)
        case "agent_attention_required":
            let n = p["notification"]
            onAttention?(AttentionEvent(
                serverId: id, agentId: p["agentId"]?.stringValue ?? "", reason: p["reason"]?.stringValue ?? "",
                title: n?["title"]?.stringValue ?? "", body: n?["body"]?.stringValue ?? "",
                shouldNotify: p["shouldNotify"]?.boolValue ?? false,
                shouldPush: p["shouldPush"]?.boolValue))
        default:
            handleHostPane(type, p)
        }
    }

    // MARK: Timelines

    /// Call when a session screen appears.
    public func openTimeline(_ agentId: String) {
        finishReducingStream(agentId)
        if timelineWatchers[agentId] == nil { invalidateTimelineLoad(agentId) }
        focusedAgentId = agentId
        sendHeartbeat()
        timelineWatchers[agentId, default: 0] += 1
        recentTimelines.removeAll { $0 == agentId }
        recentTimelines.append(agentId)
        timelineInterestRevision += 1
        scheduleTimelineSync()
    }

    public func closeTimeline(_ agentId: String) {
        finishReducingStream(agentId)
        if focusedAgentId == agentId { focusedAgentId = nil; sendHeartbeat() }
        if let count = timelineWatchers[agentId], count > 1 {
            timelineWatchers[agentId] = count - 1
        } else {
            timelineWatchers[agentId] = nil
            invalidateTimelineLoad(agentId)
        }
        timelineInterestRevision += 1
        scheduleTimelineSync()
        trimTimelineCache()
    }

    /// 串行提交订阅集合：快速 A→B→C 时，旧请求不能覆盖新选择。全局 agent/通知订阅不受影响。
    private func scheduleTimelineSync() {
        guard state == .connected, let c = connection, timelineSyncTask == nil else { return }
        timelineSyncTask = Task {
            defer { if connection === c { timelineSyncTask = nil } }
            while !Task.isCancelled, connection === c {
                let revision = timelineInterestRevision
                let ids = openAgents
                for id in ids { timelines.setLoadError(nil, for: id) }
                do {
                    for id in ids { SessionSwitchTrace.mark(id, "subscribeStart") }
                    try await resubscribeTimelines(c, agentIds: ids)
                    for id in ids { SessionSwitchTrace.mark(id, "subscribeEnd") }
                    for id in ids where timelineWatchers[id] != nil {
                        guard connection === c, !Task.isCancelled else { return }
                        await catchUp(id, c)
                    }
                } catch {
                    guard !(await c.isClosed), connection === c, !Task.isCancelled else { return }
                    for id in openAgents {
                        timelines.setLoadError(String(localized: "加载历史失败：\(error)", bundle: .module), for: id)
                    }
                }
                if revision == timelineInterestRevision { break }
            }
        }
    }

    /// How many closed sessions' timelines a host keeps beside the open ones, most recent first.
    public static let closedTimelinesKept = 8

    private func trimTimelineCache() {
        let inactive = recentTimelines.filter { timelineWatchers[$0] == nil && catchingUp[$0] == nil }
        for id in inactive.dropLast(Self.closedTimelinesKept) {
            timelines[id] = nil
            timelines.setLoadError(nil, for: id)
            streamBuffer[id] = nil
            recentTimelines.removeAll { $0 == id }
        }
    }

    private func resubscribeTimelines(_ c: DaemonConnection, agentIds: [String]) async throws {
        let old = timelineSubscriptionId
        let r = try await c.request("agent.timeline.set_subscription.request", ["agentIds": .array(agentIds.map { .string($0) })])
        guard connection === c, !Task.isCancelled else { return }
        timelineSubscriptionId = r["payload"]?["subscriptionId"]?.stringValue
        for id in agentIds { SessionSwitchTrace.mark(id, "subscriptionAcknowledged") }
        if let old, old != timelineSubscriptionId {
            // The replacement subscription is already active. Releasing the old ID must not
            // add another network round trip before the selected session can fetch its tail.
            Task { _ = try? await c.request("subscription.release.request", ["subscriptionId": .string(old)]) }
        }
    }

    /// Fetch the tail (first open / epoch change) or forward from endCursor until caught up, then replay buffered stream events.
    func catchUp(_ agentId: String, _ c: DaemonConnection, full: Bool = false) async {
        guard connection === c, !Task.isCancelled, catchingUp[agentId]?.connection !== c || full else { return }
        finishReducingStream(agentId)
        let load = TimelineLoad(c)
        catchingUp[agentId] = load
        timelines.setLoading(true, for: agentId)
        defer {
            if catchingUp[agentId] === load {
                catchingUp[agentId] = nil
                timelines.setLoading(false, for: agentId)
            }
            trimTimelineCache()
        }
        var timeline = timelines[agentId] ?? AgentTimeline()
        let startEnd = timeline.endSeq
        var pages = 0
        var params: [String: JSONValue] = ["agentId": .string(agentId), "projection": "projected"]
        let kind: SessionOpenPhases.Kind
        if !full, let cursor = timeline.endCursor {
            kind = .afterCursor
            params["direction"] = "after"
            params["cursor"] = cursor
        } else {
            kind = full ? .full : .coldTail
            params["direction"] = "tail"
            // A whole turn can be arbitrarily long. Let backward paging fill in its start.
            params["limit"] = full ? 0 : 40
        }
        let open = SessionOpenPhases.request(host: id, agent: agentId, kind: kind)
        do {
            for _ in 0..<50 {
                SessionSwitchTrace.mark(agentId, "fetchStart")
                let r = try await c.request("fetch_agent_timeline_request", params, timeout: .seconds(full ? 120 : 60), open: open)
                SessionSwitchTrace.mark(agentId, "fetchReturned")
                guard connection === c, !Task.isCancelled, catchingUp[agentId] === load else { return }
                guard let p = r["payload"] else { break }
                if let e = p["error"], e != .null {
                    let error = e["message"]?.stringValue ?? e.stringValue ?? String(localized: "加载历史失败", bundle: .module)
                    timelines.setLoadError(error, for: agentId)
                    return
                }
                let bufferedBeforeBuild = streamBuffer[agentId]?.count ?? 0
                // Use the same page with all intervening local edits, in their original order.
                // Applying them before the page lets history confirm an optimistic row.
                while true {
                    let edits = load.localEdits
                    let reduced = await reduceTimelinePage(timeline, p, edits, open)
                    guard connection === c, !Task.isCancelled, catchingUp[agentId] === load else { return }
                    let arrivals = (streamBuffer[agentId] ?? []).dropFirst(bufferedBeforeBuild)
                    if let latest = arrivals.last(where: { $0["seq"]?.doubleValue != nil && $0["epoch"]?.stringValue != nil }),
                       let epoch = latest["epoch"]?.stringValue, epoch != reduced.epoch,
                       let first = arrivals.firstIndex(where: { $0["seq"]?.doubleValue != nil && $0["epoch"]?.stringValue == epoch }) {
                        // The fresh tail supersedes the frame that detected the epoch change.
                        replaceTimeline(agentId, replay: arrivals.suffix(from: arrivals.index(after: first)))
                        return
                    }
                    guard edits.count == load.localEdits.count else { continue }
                    load.localEdits.removeAll()
                    timeline = reduced
                    break
                }
                pages += 1
                if let a = p["agent"].flatMap(Agent.init) { acceptAgentSnapshot(a) }
                guard p["hasNewer"]?.boolValue == true, let cursor = timeline.endCursor else { break }
                params["direction"] = "after"
                params["cursor"] = cursor
                params["limit"] = nil
            }
        } catch {
            guard !(await c.isClosed), connection === c, !Task.isCancelled, catchingUp[agentId] === load else { return }
            timelines.setLoadError(String(localized: "加载历史失败：\(error)", bundle: .module), for: agentId)
            return
        }
        timelines.setLoadError(nil, for: agentId)
        timelines[agentId] = timeline
        if let open { SessionOpenPhases.published(open, revision: timeline.revision) }
        SessionSwitchTrace.mark(agentId, "historyPublished", detail: "rows=\(timeline.rows.count) pages=\(pages)")
        let buffered = streamBuffer.removeValue(forKey: agentId) ?? []
        // 回放已进入同步后的时间线；否则 applyStream 会把它们再次放回缓冲区。
        catchingUp[agentId] = nil
        timelines.setLoading(false, for: agentId)
        // 诊断（实时推送时文字偶尔停在第一块）：只记补拉，不记正常推送。
        AppLog.shared.record("时间线", "\(agentId.prefix(8)) 补拉 endSeq \(startEnd.map(String.init) ?? "空")→\(timeline.endSeq.map(String.init) ?? "空")，\(pages) 页，回放缓冲 \(buffered.count) 条：\(buffered.compactMap { $0["seq"]?.doubleValue.map { String(Int($0)) } }.joined(separator: ","))")
        await handleTimelineEvents(buffered, countPushes: false, checkSubscription: false)
    }

    func handleTimelineEvents(_ payloads: [JSONValue], countPushes: Bool = true, checkSubscription: Bool = true) async {
        if countPushes { pushCounts["agent_stream", default: 0] += payloads.count }
        var byAgent: [String: [JSONValue]] = [:]
        for payload in payloads {
            if checkSubscription, let sub = payload["subscriptionId"]?.stringValue,
               sub != timelineSubscriptionId, !subscriptionIds.contains(sub), !terminalStreamSubs.values.contains(sub) { continue }
            guard let agentId = payload["agentId"]?.stringValue, timelineWatchers[agentId] != nil else { continue }
            if checkSubscription, let item = payload["event"]?["item"], item["type"]?.stringValue == "tool_call",
               item["detail"]?["type"]?.stringValue == "sub_agent" {
                noteProviderSubagentLaunch(agentId)
            }
            byAgent[agentId, default: []].append(payload)
        }
        var batches: [String: TimelineStreamBatch] = [:]
        for (agentId, frames) in byAgent {
            finishReducingStream(agentId)
            guard catchingUp[agentId] == nil, streamBuffer[agentId] == nil, let timeline = timelines[agentId] else {
                streamBuffer[agentId, default: []].append(contentsOf: frames)
                continue
            }
            let batch = TimelineStreamBatch(timeline: timeline, payloads: frames)
            reducingStreams[agentId] = batch
            batches[agentId] = batch
        }
        guard !batches.isEmpty else { return }
        let inputs = batches
        let results = await Task.detached(priority: .userInitiated) {
            inputs.mapValues { $0.reduce() }
        }.value
        for (agentId, result) in results where reducingStreams[agentId]?.id == inputs[agentId]?.id {
            publishStream(agentId, result)
        }
    }

    // A local edit, history response or connection teardown can arrive while reduction is in
    // flight. Finish that session's accepted frames first and invalidate the detached result.
    private func finishReducingStream(_ agentId: String) {
        guard let batch = reducingStreams[agentId] else { return }
        publishStream(agentId, batch.reduce())
    }

    private func publishStream(_ agentId: String, _ result: TimelineStreamBatch.Result) {
        reducingStreams[agentId] = nil
        if result.recovery != .epochChanged, let current = timelines[agentId],
           current.revision != result.timeline.revision || current.endSeq != result.timeline.endSeq {
            timelines[agentId] = result.timeline
        }
        switch result.recovery {
        case .gap:
            streamBuffer[agentId, default: []].append(contentsOf: result.remaining)
            if let c = connection { Task { await catchUp(agentId, c) } }
        case .epochChanged:
            replaceTimeline(agentId, replay: result.remaining)
        default:
            break
        }
    }

    /// Retry after a failed history load.
    public func retryTimeline(_ agentId: String) {
        timelines.setLoadError(nil, for: agentId)
        guard let c = connection else { return }
        invalidateTimelineLoad(agentId)
        timelines.setLoading(true, for: agentId)
        if timelineWatchers[agentId] != nil { scheduleTimelineSync() }
        else { Task { await catchUp(agentId, c) } }
    }

    func reloadTimeline(_ agentId: String) {
        finishReducingStream(agentId)
        replaceTimeline(agentId, replay: [])
    }

    private func invalidateTimelineLoad(_ agentId: String) {
        if catchingUp.removeValue(forKey: agentId) != nil { timelines.setLoading(false, for: agentId) }
    }

    private func replaceTimeline(_ agentId: String, replay: ArraySlice<JSONValue>) {
        invalidateTimelineLoad(agentId)
        if let current = timelines[agentId] { timelines[agentId] = current.pendingOnly() }
        streamBuffer[agentId] = nil
        guard timelineWatchers[agentId] != nil else { return }
        streamBuffer[agentId] = Array(replay)
        guard let c = connection else { return }
        timelines.setLoading(true, for: agentId)
        Task { await catchUp(agentId, c) }
    }

    public func loadOlder(_ agentId: String) async {
        finishReducingStream(agentId)
        guard let c = connection, let t = timelines[agentId], t.hasOlder, let cursor = t.startCursor else { return }
        guard let r = try? await c.request("fetch_agent_timeline_request", [
            "agentId": .string(agentId), "direction": "before", "cursor": cursor, "limit": 40, "projection": "projected",
        ]), let p = r["payload"], connection === c else { return }
        guard p["error"] == nil || p["error"] == .null else { return }
        let edit: AgentTimeline.LocalEdit = { timeline in
            guard timeline.startCursor == cursor else { return }
            timeline.applyProjectedOlderPage(p)
        }
        while connection === c, !Task.isCancelled {
            finishReducingStream(agentId)
            guard let base = timelines[agentId], base.startCursor == cursor, base.hasOlder else { return }
            let merged = await Task.detached(priority: .userInitiated) {
                var timeline = base
                edit(&timeline)
                return timeline
            }.value
            guard connection === c, !Task.isCancelled else { return }
            finishReducingStream(agentId)
            guard let latest = timelines[agentId], latest.startCursor == cursor, latest.hasOlder else { return }
            // A live batch can land during the merge. Reuse the page with the newer base.
            guard latest.revision == base.revision, latest.endCursor == base.endCursor else { continue }
            if let load = catchingUp[agentId] { load.localEdits.append(edit) }
            timelines[agentId] = merged
            return
        }
    }

    private func editTimeline(_ agentId: String, create: Bool = false, _ edit: @escaping AgentTimeline.LocalEdit) {
        finishReducingStream(agentId)
        if let load = catchingUp[agentId] { load.localEdits.append(edit) }
        guard var timeline = timelines[agentId] ?? (create ? AgentTimeline() : nil) else { return }
        edit(&timeline)
        timelines[agentId] = timeline
    }

    /// A subagent is nested under its parent only when the parent is on this host and still listed;
    /// sessions started from another machine, or whose parent is archived, show as top-level.
    public func isNested(_ agent: Agent) -> Bool {
        guard let parent = agent.parentAgentId else { return false }
        if let server = agent.parentServerId, server != id { return false }
        return agents[parent] != nil
    }

    // MARK: Actions

    public enum ActionError: Error, CustomStringConvertible {
        case notConnected
        case rejected(String)
        public var description: String {
            switch self {
            case .notConnected: String(localized: "未连接", bundle: .module)
            case .rejected(let m): m
            }
        }
    }

    func conn() throws -> DaemonConnection {
        guard let connection else { throw ActionError.notConnected }
        return connection
    }

    func check(_ r: JSONValue) throws {
        let p = r["payload"]
        if p?["accepted"]?.boolValue == false || (p?["error"] != nil && p?["error"] != .null) {
            throw ActionError.rejected(p?["error"]?.stringValue ?? p?["error"]?["message"]?.stringValue ?? String(localized: "请求被拒绝", bundle: .module))
        }
    }

    /// Optimistic previews. Durable cross-device references live in the host's message-image store.
    public private(set) var sentImages: [String: [ImageAttachment]] = [:]

    public func send(_ text: String, to agentId: String, steer: Bool, images: [ImageAttachment] = [], attachments: [JSONValue] = [], messageID: String? = nil, timeout: Duration = .seconds(60)) async throws {
        let c = try conn()
        await c.drainTimelineEvents()
        try Task.checkCancellation()
        guard connection === c, !(await c.isClosed), connection === c else { throw ActionError.notConnected }
        let messageId = messageID ?? "msg_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        if !images.isEmpty { sentImages[messageId] = images }
        let timestamp = Date()
        editTimeline(agentId, create: true) { $0.appendPendingUserMessage(text: text, messageId: messageId, timestamp: timestamp) }
        var params: [String: JSONValue] = [
            "agentId": .string(agentId), "text": .string(text), "messageId": .string(messageId),
            "activeTurnBehavior": steer ? "steer" : "interrupt",
        ]
        if !images.isEmpty {
            params["images"] = .array(images.map(\.json))
        }
        if !attachments.isEmpty { params["attachments"] = .array(attachments) }
        do {
            try await persistMessageImages(images, messageId: messageId)
            try Task.checkCancellation()
            try check(try await c.request("send_agent_message_request", params, timeout: timeout))
        } catch {
            editTimeline(agentId) { $0.dropPendingUserMessage(messageId) }
            sentImages[messageId] = nil
            throw error
        }
    }

    public func cancel(_ agentId: String) async throws {
        try check(try await conn().request("cancel_agent_request", ["agentId": .string(agentId)]))
    }

    /// Bounded reads for companion clients; these do not change the phone's focused session,
    /// timeline subscriptions, sidebar filter, or pagination.
    public func fetchRecentAgents(limit: Int = 60, timeout: Duration = .seconds(10)) async throws -> [Agent] {
        let r = try await conn().request("fetch_agents_request", [
            "scope": "active", "filter": ["includeArchived": false, "includeBackground": false], "sort": [["key": "updated_at", "direction": "desc"]],
            "page": ["limit": .number(Double(min(max(limit, 1), 200)))],
        ], timeout: timeout)
        try check(r)
        return (r["payload"]?["entries"]?.arrayValue ?? []).compactMap { Agent($0["agent"] ?? $0) }
            .filter { !$0.isBackground && $0.archivedAt == nil }
    }

    public func fetchAgentSnapshot(_ agentId: String, timeout: Duration = .seconds(8)) async throws -> Agent {
        let r = try await conn().request("fetch_agent_request", ["agentId": .string(agentId)], timeout: timeout)
        try check(r)
        guard let agent = r["payload"]?["agent"].flatMap(Agent.init) else { throw ActionError.rejected(String(localized: "会话已不存在", bundle: .module)) }
        acceptAgentSnapshot(agent)
        return agent
    }

    public func fetchRecentTimeline(_ agentId: String, limit: Int = 30, timeout: Duration = .seconds(8)) async throws -> AgentTimeline {
        let r = try await conn().request("fetch_agent_timeline_request", [
            "agentId": .string(agentId), "projection": "projected", "direction": "tail", "limit": .number(Double(limit)),
        ], timeout: timeout)
        try check(r)
        guard let payload = r["payload"] else { throw ActionError.rejected(String(localized: "未收到会话消息", bundle: .module)) }
        var timeline = AgentTimeline()
        timeline.applyPage(payload)
        return timeline
    }

    /// `response` is e.g. `["behavior": "allow"]` or `["behavior": "deny", "message": "Denied by user"]`.
    public func respond(to permission: PermissionRequest, agentId: String, response: [String: JSONValue]) async throws {
        let c = try conn()
        // The permission ID is also the correlation ID of the daemon's resolution.
        _ = try await c.request("agent_permission_response", [
            "agentId": .string(agentId), "response": .object(response),
        ], timeout: .seconds(15), requestId: permission.id)
        refreshAgent(agentId)
    }

    public func setMode(_ agentId: String, modeId: String) async throws {
        try check(try await conn().request("set_agent_mode_request", ["agentId": .string(agentId), "modeId": .string(modeId)]))
    }

    public func setThinking(_ agentId: String, optionId: String?) async throws {
        try check(try await conn().request("set_agent_thinking_request", ["agentId": .string(agentId), "thinkingOptionId": optionId.map(JSONValue.string) ?? .null]))
    }

    public func setFeature(_ agentId: String, featureId: String, value: JSONValue) async throws {
        try check(try await conn().request("set_agent_feature_request", ["agentId": .string(agentId), "featureId": .string(featureId), "value": value]))
    }

    public struct Command: Sendable, Identifiable, Hashable {
        public let name: String
        public let description: String
        public let argumentHint: String
        public let isSkill: Bool
        public var id: String { name }
    }

    /// Slash commands and skills for autocomplete (cached 60 s per agent like the official app).
    public func listCommands(_ agentId: String) async -> [Command] {
        (try? await fetchCommands(agentId)) ?? commandCache[agentId]?.list ?? []
    }

    /// 菜单需要区分请求失败和确实没有命令；重试时绕过缓存。
    public func fetchCommands(_ agentId: String, forceRefresh: Bool = false) async throws -> [Command] {
        if !forceRefresh, let c = commandCache[agentId], Date().timeIntervalSince(c.at) < 60 { return c.list }
        let r = try await conn().request("list_commands_request", ["agentId": .string(agentId)])
        if let error = r["payload"]?["error"]?.stringValue {
            throw DaemonConnectionError.rpc(requestType: "list_commands_request", code: nil, message: error)
        }
        let list = (r["payload"]?["commands"]?.arrayValue ?? []).compactMap { c -> Command? in
            guard let name = c["name"]?.stringValue else { return nil }
            return Command(name: name, description: c["description"]?.stringValue ?? "", argumentHint: c["argumentHint"]?.stringValue ?? "",
                           isSkill: c["kind"]?.stringValue == "skill")
        }
        commandCache[agentId] = (Date(), list)
        return list
    }
    @ObservationIgnored private var commandCache: [String: (at: Date, list: [Command])] = [:]

    public struct PathSuggestion: Sendable, Hashable, Identifiable {
        public let path: String
        public let isDirectory: Bool
        public var id: String { path }
    }

    /// File/directory search under `cwd` for @mentions (or under $HOME without cwd).
    public func pathSuggestions(cwd: String?, query: String, includeFiles: Bool = true) async -> [PathSuggestion] {
        var params: [String: JSONValue] = ["query": .string(query), "limit": 50, "includeFiles": .bool(includeFiles), "includeDirectories": true]
        if let cwd { params["cwd"] = .string(cwd) }
        guard let r = try? await connection?.request("directory_suggestions_request", params) else { return [] }
        if let entries = r["payload"]?["entries"]?.arrayValue {
            return entries.compactMap { e in e["path"]?.stringValue.map { PathSuggestion(path: $0, isDirectory: e["kind"]?.stringValue == "directory") } }
        }
        return (r["payload"]?["directories"]?.arrayValue ?? []).compactMap { $0.stringValue.map { PathSuggestion(path: $0, isDirectory: true) } }
    }

    /// Rewinds to a user message. Non-"files" modes rebuild the timeline (the daemon pushes a replacement).
    public func rewind(_ agentId: String, messageId: String, mode: String) async throws {
        let r = try await conn().request("agent.rewind.request", ["agentId": .string(agentId), "messageId": .string(messageId), "mode": .string(mode)])
        if r["payload"]?["ok"]?.boolValue == false { throw ActionError.rejected(r["payload"]?["error"]?.stringValue ?? String(localized: "回退失败", bundle: .module)) }
        if mode != "files" { reloadTimeline(agentId) }
    }

    /// Serializes the conversation (up to a message) into a text attachment for a new chat.
    public func forkContext(_ agentId: String, boundaryMessageId: String?) async throws -> JSONValue {
        var params: [String: JSONValue] = ["agentId": .string(agentId)]
        if let boundaryMessageId { params["boundaryMessageId"] = .string(boundaryMessageId) }
        let r = try await conn().request("agent.fork_context.request", params)
        guard let a = r["payload"]?["attachment"], a != .null else { throw ActionError.rejected(r["payload"]?["error"]?.stringValue ?? String(localized: "分叉失败", bundle: .module)) }
        return a
    }

    public func detach(_ agentId: String) async throws {
        try check(try await conn().request("agent.detach.request", ["agentId": .string(agentId)]))
    }

    /// Reload: interrupt, rehydrate from the provider's history, refetch the timeline.
    public func reload(_ agentId: String) async throws {
        _ = try await conn().request("refresh_agent_request", ["agentId": .string(agentId)], timeout: .seconds(120))
        reloadTimeline(agentId)
    }

    // MARK: Workspaces

    /// The host's home directory, inferred from workspace paths (`/Users/<name>` or `/home/<name>`).
    public var homeDirectory: String? {
        for path in workspaces.values.map(\.directory) + projects.values.map(\.rootPath) {
            let parts = path.split(separator: "/", omittingEmptySubsequences: true)
            if parts.count >= 2, parts[0] == "Users" || parts[0] == "home" { return "/" + parts[0] + "/" + parts[1] }
        }
        return nil
    }

    public struct BranchOption: Sendable, Hashable, Identifiable {
        public let refName: String
        public let label: String
        public let detail: String
        public var id: String { refName }
    }

    public struct ChangeRequest: Sendable, Hashable, Identifiable {
        public let number: Int
        public let title: String
        public let headRefName: String
        public let forge: String?
        public let projectPath: String?
        public var id: Int { number }
    }

    /// Remote branches first (they are the default base), then local ones. Official: new-workspace-picker-item.ts.
    public func branchSuggestions(cwd: String, query: String) async -> [BranchOption] {
        guard let r = try? await connection?.request("branch_suggestions_request", ["cwd": .string(cwd), "query": .string(query), "limit": 20]) else { return [] }
        let p = r["payload"]
        if let details = p?["branchDetails"]?.arrayValue, !details.isEmpty {
            var remote: [BranchOption] = [], local: [BranchOption] = []
            for d in details {
                guard let name = d["name"]?.stringValue else { continue }
                if d["hasRemote"]?.boolValue == true { remote.append(BranchOption(refName: "refs/remotes/origin/" + name, label: name, detail: "origin")) }
                if d["hasLocal"]?.boolValue == true {
                    let ahead = Int(d["localAhead"]?.doubleValue ?? 0), behind = Int(d["localBehind"]?.doubleValue ?? 0)
                    let diverged = d["hasRemote"]?.boolValue == true && (ahead > 0 || behind > 0)
                    if d["hasRemote"]?.boolValue != true || diverged {
                        local.append(BranchOption(refName: "refs/heads/" + name, label: name, detail: diverged ? String(localized: "本地 ↑\(ahead) ↓\(behind)", bundle: .module) : String(localized: "本地", bundle: .module)))
                    }
                }
                if d["hasRemote"] == nil && d["hasLocal"] == nil { local.append(BranchOption(refName: name, label: name, detail: "")) }
            }
            return remote + local
        }
        return (p?["branches"]?.arrayValue ?? []).compactMap { $0.stringValue.map { BranchOption(refName: $0, label: $0, detail: "") } }
    }

    /// Open PRs for the "start from" picker; empty unless the forge CLI is authenticated.
    public func searchChangeRequests(cwd: String, query: String) async -> [ChangeRequest] {
        guard serverInfo?.hasFeature("forgeSearch") == true,
              let r = try? await connection?.request("forge.search.request", ["cwd": .string(cwd), "query": .string(query), "limit": 20, "kinds": ["change_request"]]),
              r["payload"]?["authState"]?.stringValue == "authenticated" else { return [] }
        return (r["payload"]?["items"]?.arrayValue ?? []).compactMap { i in
            guard let n = i["number"]?.doubleValue, let head = i["headRefName"]?.stringValue else { return nil }
            return ChangeRequest(number: Int(n), title: i["title"]?.stringValue ?? "", headRefName: head,
                                 forge: i["forge"]?.stringValue, projectPath: i["projectPath"]?.stringValue)
        }
    }

    /// Creates a workspace (local directory or new worktree), optionally with a first agent. Waits for the whole creation.
    /// Returns (workspaceId, agentId).
    public func createWorkspace(source: JSONValue, title: String? = nil, agentConfig: [String: JSONValue]? = nil,
                                prompt: String? = nil, images: [ImageAttachment] = [], attachments: [JSONValue] = []) async throws -> (String?, String?) {
        var params: [String: JSONValue] = ["idempotencyKey": .string("ws-" + UUID().uuidString.lowercased()), "source": source]
        if let title { params["title"] = .string(title) }
        if let agentConfig {
            var agent: [String: JSONValue] = ["config": .object(agentConfig), "labels": [:]]
            if let prompt {
                agent["initialPrompt"] = .string(prompt)
                let mid = "msg_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                agent["clientMessageId"] = .string(mid)
                if !images.isEmpty {
                    try await persistMessageImages(images, messageId: mid)
                    sentImages[mid] = images
                    agent["images"] = .array(images.map(\.json))
                }
            }
            if !attachments.isEmpty { agent["attachments"] = .array(attachments) }
            params["agent"] = .object(agent)
        }
        let r = try await conn().request("workspace.create.request", params, timeout: .seconds(900))
        let p = r["payload"]
        if let e = p?["error"], e != .null { throw ActionError.rejected(e.stringValue ?? e["message"]?.stringValue ?? String(localized: "创建工作区失败", bundle: .module)) }
        if let w = p?["workspace"].flatMap(Workspace.init) { acceptWorkspace(w) }
        if let a = p?["agent"].flatMap(Agent.init) { acceptAgentSnapshot(a) }
        return (p?["workspace"]?["id"]?.stringValue, p?["agent"]?["id"]?.stringValue)
    }

    /// Registers a directory as a project (idempotent).
    public func addProject(cwd: String) async throws -> Project? {
        let r = try await conn().request("project.add.request", ["cwd": .string(cwd)])
        if r["payload"]?["errorCode"]?.stringValue == "directory_not_found" { throw ActionError.rejected(String(localized: "目录不存在", bundle: .module)) }
        if let e = r["payload"]?["error"], e != .null { throw ActionError.rejected(e.stringValue ?? String(localized: "添加项目失败", bundle: .module)) }
        let p = r["payload"]?["project"].flatMap(Project.init)
        if let p { setDirectoryProject(p, id: p.id) }
        return p
    }

    /// Folders sessions of one provider ran in over the last 30 days, minus existing projects (`projectSuggestions`).
    /// Scans the provider's history, so ask per provider: a slow one then holds up only itself.
    public func projectSuggestions(provider: String) async throws -> [ProjectSuggestion] {
        let r = try await conn().request("project.suggestions.request", ["providers": [.string(provider)]], timeout: .seconds(60))
        return (r["payload"]?["suggestions"]?.arrayValue ?? []).compactMap(ProjectSuggestion.init)
    }

    /// Creates `parent/name` on the host and registers it as a project.
    public func createProjectDirectory(parent: String, name: String) async throws -> Project? {
        let r = try await conn().request("project.create_directory.request", ["parentPath": .string(parent), "name": .string(name)], timeout: .seconds(60))
        let p = r["payload"]
        if let e = p?["error"], e != .null {
            let messages = ["invalid_name": String(localized: "名字不合法", bundle: .module), "parent_directory_not_found": String(localized: "父目录不存在", bundle: .module), "directory_exists": String(localized: "这个目录已经存在", bundle: .module),
                            "permission_denied": String(localized: "没有权限", bundle: .module), "registration_failed": String(localized: "目录建好了，但注册项目失败", bundle: .module)]
            throw ActionError.rejected(p?["errorCode"]?.stringValue.flatMap { messages[$0] } ?? e.stringValue ?? String(localized: "新建目录失败", bundle: .module))
        }
        let project = p?["project"].flatMap(Project.init)
        if let project { setDirectoryProject(project, id: project.id) }
        return project
    }

    public struct GitHubRepo: Sendable, Identifiable, Hashable {
        public let id: String
        public let nameWithOwner: String
        public let name: String
        public let description: String?
        public let isPrivate: Bool
        public let cloneUrl: String
    }

    /// Repositories visible to the host's GitHub account; `unavailable` explains why search does not work.
    public func searchGitHubRepositories(_ query: String) async throws -> (repos: [GitHubRepo], unavailable: String?) {
        let r = try await conn().request("workspace.github.search_repositories.request", ["query": .string(query), "limit": 30], timeout: .seconds(30))
        let p = r["payload"]
        let repos = (p?["repositories"]?.arrayValue ?? []).compactMap { v -> GitHubRepo? in
            guard let id = v["id"]?.stringValue, let nwo = v["nameWithOwner"]?.stringValue, let url = v["cloneUrl"]?.stringValue else { return nil }
            return GitHubRepo(id: id, nameWithOwner: nwo, name: v["name"]?.stringValue ?? nwo, description: v["description"]?.stringValue,
                              isPrivate: v["visibility"]?.stringValue != "public", cloneUrl: url)
        }
        let status = p?["status"]?.stringValue
        let unavailable: String? = switch status {
        case "unavailable": String(localized: "主机上没有安装 gh，不能搜索，可以直接填仓库地址", bundle: .module)
        case "unauthenticated": String(localized: "主机上的 gh 未登录，不能搜索，可以直接填仓库地址", bundle: .module)
        case "error": p?["error"]?.stringValue ?? String(localized: "搜索 GitHub 仓库失败", bundle: .module)
        default: nil
        }
        return (repos, unavailable)
    }

    /// Clones into `parent/<repo name>` on the host and registers the project. Can take minutes.
    public func cloneGitHubRepository(_ repo: String, protocol proto: String?, parent: String) async throws -> Project? {
        var params: [String: JSONValue] = ["repo": .string(repo), "targetDirectory": .string(parent)]
        if let proto { params["cloneProtocol"] = .string(proto) }
        let r = try await conn().request("project.github.clone.request", params, timeout: .seconds(300))
        if let e = r["payload"]?["error"], e != .null { throw ActionError.rejected(e.stringValue ?? String(localized: "克隆失败", bundle: .module)) }
        let project = r["payload"]?["project"].flatMap(Project.init)
        if let project { setDirectoryProject(project, id: project.id) }
        return project
    }

    /// `name` nil or empty reverts to the name derived from the directory.
    public func renameProject(_ id: String, name: String?) async throws {
        let c = try conn()
        let r = try await c.request("project.rename.request", ["projectId": .string(id), "customName": name.flatMap { $0.isEmpty ? nil : .string($0) } ?? .null])
        if let e = r["payload"]?["error"], e != .null { throw ActionError.rejected(e.stringValue ?? e["message"]?.stringValue ?? String(localized: "重命名失败", bundle: .module)) }
        if connection === c { projectsAwaitingEnrichment.remove(id) }
    }

    /// Sets the project's icon from image bytes (base64; the daemon accepts a square PNG/JPEG/GIF/WebP up to
    /// 1024×1024 and 512 KB), or back to the automatic one when `base64` is nil. Feature `projectCustomIcon`.
    public func setProjectIcon(_ id: String, base64: String?) async throws {
        let c = try conn()
        let source: JSONValue = base64.map { ["type": "upload", "data": .string($0)] } ?? ["type": "automatic"]
        try check(try await c.request("project.icon.set.request", ["projectId": .string(id), "source": source]))
        if connection === c { projectsAwaitingEnrichment.remove(id) }
    }

    /// Removes the project from Paseo (files on disk stay).
    public func removeProject(_ id: String) async throws {
        let r = try await conn().request("project.remove.request", ["projectId": .string(id)], timeout: .seconds(120))
        if let e = r["payload"]?["error"], e != .null { throw ActionError.rejected(e.stringValue ?? e["message"]?.stringValue ?? String(localized: "移除失败", bundle: .module)) }
        setDirectoryProject(nil, id: id)
    }

    public func renameWorkspace(_ id: String, title: String?) async throws {
        try check(try await conn().request("workspace.title.set.request", ["workspaceId": .string(id), "title": title.map(JSONValue.string) ?? .null]))
    }

    public func pinWorkspace(_ id: String, pinned: Bool) async throws {
        try check(try await conn().request("workspace.pin.set.request", ["workspaceId": .string(id), "pinned": .bool(pinned)]))
    }

    /// 归档工作区。返回 false 表示归档还没做完就被撤销（0.16 起响应带 `canceled`，`error` 里是原因），不算失败。
    @discardableResult
    public func archiveWorkspace(_ id: String) async throws -> Bool {
        let r = try await conn().request("archive_workspace_request", ["workspaceId": .string(id)], timeout: .seconds(120))
        if r["payload"]?["canceled"]?.boolValue == true { return false }
        if let e = r["payload"]?["error"], e != .null { throw ActionError.rejected(e.stringValue ?? String(localized: "归档失败", bundle: .module)) }
        removeWorkspaceFromDirectory(id)
        return true
    }

    /// 已归档的工作区能不能恢复（官方 workspace.recovery.inspect）：返回 state.kind，如 "recoverable"。
    public func inspectWorkspaceRecovery(_ id: String) async throws -> JSONValue {
        let r = try await conn().request("workspace.recovery.inspect.request", ["workspaceId": .string(id)], timeout: .seconds(30))
        return r["payload"]?["state"] ?? .null
    }

    /// 恢复已归档的工作区（官方 workspace.recovery.restore）。会话还活着而工作区被归档时，官方客户端看不到这个会话，恢复后才会出现。
    public func restoreWorkspace(_ id: String) async throws {
        let r = try await conn().request("workspace.recovery.restore.request", ["workspaceId": .string(id)], timeout: .seconds(120))
        if r["payload"]?["accepted"]?.boolValue != true {
            throw ActionError.rejected(r["payload"]?["error"]?.stringValue ?? String(localized: "恢复失败", bundle: .module))
        }
    }

    public func markWorkspaceRead(_ id: String) async throws {
        _ = try await conn().request("workspace.clear_attention.request", ["workspaceId": .string(id)])
    }

    public func markWorkspaceUnread(_ id: String) async throws {
        let r = try await conn().request("workspace.mark_unread.request", ["workspaceId": .string(id)])
        if r["payload"]?["success"]?.boolValue == false { throw ActionError.rejected(r["payload"]?["error"]?.stringValue ?? String(localized: "没有可标为未读的会话", bundle: .module)) }
    }

    // MARK: Schedules (no push: callers refetch)

    public func listSchedules(timeout: Duration = .seconds(60)) async throws -> [Schedule] {
        let r = try await conn().request("schedule/list", timeout: timeout)
        try check(r)
        return (r["payload"]?["schedules"]?.arrayValue ?? []).compactMap(Schedule.init)
    }

    public func inspectSchedule(_ id: String, timeout: Duration = .seconds(60)) async throws -> Schedule? {
        let r = try await conn().request("schedule/inspect", ["scheduleId": .string(id)], timeout: timeout)
        try check(r)
        return r["payload"]?["schedule"].flatMap(Schedule.init)
    }

    public func scheduleAction(_ action: String, _ id: String) async throws {
        // run-once replies only when the run ends; don't block the UI on it.
        let timeout: Duration = action == "run-once" ? .seconds(3600) : .seconds(60)
        _ = try await conn().request("schedule/" + action, ["scheduleId": .string(id)], timeout: timeout)
    }

    @discardableResult
    public func createSchedule(_ params: [String: JSONValue]) async throws -> Schedule {
        let r = try await conn().request("schedule/create", params)
        try check(r)
        guard let schedule = r["payload"]?["schedule"].flatMap(Schedule.init) else {
            throw ActionError.rejected(String(localized: "未收到已创建的计划任务", bundle: .module))
        }
        return schedule
    }

    public func updateSchedule(_ id: String, _ params: [String: JSONValue]) async throws {
        var p = params
        p["scheduleId"] = .string(id)
        try check(try await conn().request("schedule/update", p))
    }

    public var hasZeroSub: Bool {
        state == .connected && plugins.contains { $0.id == "zerosub" && $0.isRunning }
    }

    public func zeroSubUsage(agentId: String?, refreshUsage: Bool) async throws -> ZeroSubUsage {
        try await conn().zeroSubUsage(agentId: agentId, refreshUsage: refreshUsage)
    }

    public func setModel(_ agentId: String, modelId: String?) async throws {
        try check(try await conn().request("set_agent_model_request", ["agentId": .string(agentId), "modelId": modelId.map(JSONValue.string) ?? .null]))
    }

    public func rename(_ agentId: String, to name: String) async throws {
        try check(try await conn().request("update_agent_request", ["agentId": .string(agentId), "name": .string(name)]))
    }

    /// The session leaves the subagent list as soon as the request goes out, as in the stock client, and comes
    /// back if the daemon refuses.
    public func archive(_ agentId: String) async throws {
        pendingArchive.insert(agentId)
        do {
            _ = try await conn().request("archive_agent_request", ["agentId": .string(agentId)])
        } catch {
            pendingArchive.remove(agentId)
            throw error
        }
    }

    public func clearAttention(_ agentId: String) {
        guard let c = connection, agents[agentId]?.requiresAttention == true else { return }
        Task { _ = try? await c.request("clear_agent_attention", ["agentId": .string(agentId)]) }
    }

    /// Creates a session in a workspace and sends the first prompt. Returns the new agent id.
    public func createAgent(workspace: Workspace, provider: String, model: String?, modeId: String?, thinkingOptionId: String? = nil,
                            prompt: String, images: [ImageAttachment] = [], attachments: [JSONValue] = [],
                            timeout: Duration = .seconds(60)) async throws -> String {
        try await createAgent(directory: workspace.directory, workspaceId: workspace.id, provider: provider, model: model,
                              modeId: modeId, thinkingOptionId: thinkingOptionId, prompt: prompt, images: images,
                              attachments: attachments, timeout: timeout)
    }

    /// Creates a session in `directory`, in the given workspace or, without one, in the daemon's workspace for that
    /// directory, and sends the first prompt. `title` and `labels` are set at creation. Returns the new agent id.
    public func createAgent(directory: String, workspaceId: String?, provider: String, model: String?, modeId: String?,
                            thinkingOptionId: String? = nil, title: String? = nil, labels: [String: String] = [:],
                            prompt: String, images: [ImageAttachment] = [], attachments: [JSONValue] = [],
                            timeout: Duration = .seconds(60)) async throws -> String {
        var config: [String: JSONValue] = ["provider": .string(provider), "cwd": .string(directory)]
        if let title { config["title"] = .string(title) }
        if let model { config["model"] = .string(model) }
        if let modeId { config["modeId"] = .string(modeId) }
        if let thinkingOptionId { config["thinkingOptionId"] = .string(thinkingOptionId) }
        let clientMessageId = "msg_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        try await persistMessageImages(images, messageId: clientMessageId)
        if !images.isEmpty { sentImages[clientMessageId] = images }
        var params: [String: JSONValue] = [
            "idempotencyKey": .string("create-" + UUID().uuidString.lowercased()),
            "config": .object(config),
            "initialPrompt": .string(prompt),
            "clientMessageId": .string(clientMessageId),
            "labels": .object(labels.mapValues(JSONValue.string)),
        ]
        if let workspaceId { params["workspaceId"] = .string(workspaceId) }
        if !images.isEmpty { params["images"] = .array(images.map(\.json)) }
        if !attachments.isEmpty { params["attachments"] = .array(attachments) }
        let r = try await conn().request("agent.create.request", params, timeout: timeout)
        if let e = r["payload"]?["error"], e != .null { throw ActionError.rejected(e.stringValue ?? e["message"]?.stringValue ?? String(localized: "创建失败", bundle: .module)) }
        guard let a = r["payload"]?["agent"].flatMap(Agent.init) else { throw ActionError.rejected(String(localized: "创建失败", bundle: .module)) }
        setAgent(a)
        noteSessionArrived(a, previous: nil)
        return a.id
    }

    public func loadProviders(cwd: String?) async {
        var params: [String: JSONValue] = [:]
        if let cwd { params["cwd"] = .string(cwd) }
        guard let c = connection, let r = try? await c.request("get_providers_snapshot_request", params),
              connection === c, !Task.isCancelled else { return }
        providers = r["payload"]?["entries"]?.arrayValue ?? []
        providersCwd = cwd
    }

    public func fetchHistory(search: String?) async throws -> [Agent] {
        try await fetchHistoryPage(search: search, cursor: nil).agents
    }

    /// One page of the history (newest first); `nextCursor` is nil on the last page.
    public func fetchHistoryPage(search: String?, cursor: String?, limit: Int = 100) async throws -> (agents: [Agent], nextCursor: String?) {
        var page: [String: JSONValue] = ["limit": .number(Double(min(max(limit, 1), 200)))]
        if let cursor { page["cursor"] = .string(cursor) }
        var params: [String: JSONValue] = [
            "filter": ["includeArchived": true, "includeBackground": false],
            "sort": [["key": "updated_at", "direction": "desc"]],
            "page": .object(page),
        ]
        if let search, !search.isEmpty { params["search"] = .string(search) }
        let r = try await conn().request("fetch_agent_history_request", params)
        let agents = (r["payload"]?["entries"]?.arrayValue ?? []).compactMap { Agent($0["agent"] ?? $0) }
            .filter { !$0.isBackground }
        let info = r["payload"]?["pageInfo"]
        let next = info?["hasMore"]?.boolValue == true ? info?["nextCursor"]?.stringValue : nil
        return (agents, next)
    }

    public func unarchive(_ agentId: String) async throws {
        _ = try await conn().request("refresh_agent_request", ["agentId": .string(agentId)])
    }

    /// The daemon bumps `updatedAt` on every streamed event but only pushes the agent on state changes;
    /// refetch running ones so "how long since it last did something" stays true. The answers are applied
    /// together, so one refresh changes the session table once.
    public func refreshRunningAgents() {
        guard state == .connected, let c = connection else { return }
        let ids = agents.values.filter { $0.status == .running && $0.archivedAt == nil }.map(\.id)
        guard !ids.isEmpty else { return }
        Task {
            let fetched = await withTaskGroup(of: Agent?.self) { group in
                for id in ids {
                    group.addTask {
                        let r = try? await c.request("fetch_agent_request", ["agentId": .string(id)])
                        return r?["payload"]?["agent"].flatMap(Agent.init)
                    }
                }
                var fetched: [Agent] = []
                for await agent in group {
                    if let agent { fetched.append(agent) }
                }
                return fetched
            }
            if connection === c { acceptAgentSnapshots(fetched) }
        }
    }

    private func refreshAgent(_ agentId: String) {
        guard let c = connection else { return }
        Task {
            guard let r = try? await c.request("fetch_agent_request", ["agentId": .string(agentId)]),
                  let a = r["payload"]?["agent"].flatMap(Agent.init) else { return }
            if connection === c { acceptAgentSnapshot(a) }
        }
    }

    // MARK: Presence

    /// The daemon only pushes when no client was active in the last 180 s, so report visibility promptly.
    public func setAppVisible(_ visible: Bool) {
        guard visible != appVisible else { return }
        appVisible = visible
        visibilityChangedAt = Date()
        if visible { lastActivityAt = Date() }
        sendHeartbeat()
        if visible {
            if state == .connected, let c = connection {
                Task { await c.validateOnForeground() }
            } else { retrySoonPreservingBackoff(force: false) }
            scheduleProviderRecheck()
        }
    }

    public func noteActivity() { lastActivityAt = Date() }

    /// Mac：App 是否在最前面（NSApp.isActive）。切进切出都算用户刚在这台电脑上操作过。
    public func setFrontmost(_ value: Bool) {
        guard value != frontmost else { return }
        frontmost = value
        visibilityChangedAt = Date()
        lastActivityAt = Date()
        sendHeartbeat()
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        sendHeartbeat()
        heartbeatTask = Task {
            await measureLatency()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                if Task.isCancelled { return }
                sendHeartbeat()
                #if os(iOS)
                // 连通性由 DaemonConnection 的保活单独负责；延迟数字不需要每 15 秒测速。
                guard appVisible else { continue }
                heartbeatTicks += 1
                if heartbeatTicks % 4 == 0 { await measureLatency() }
                #else
                await measureLatency()
                heartbeatTicks += 1
                #endif
                if heartbeatTicks % 2 == 0 { pollIdleProviderSubagents() }
            }
        }
    }

    /// Session `ping` → `pong` (the RPC the official app uses to pick the fastest connection). A timeout or
    /// error leaves the last value; a closed connection clears it (runLoop / stop).
    private func measureLatency() async {
        guard let c = connection else { return }
        let start = ContinuousClock.now
        // Whole milliseconds: the daemon ignores a fractional clientSentAt (no pong, the request times out).
        let sent = (Date().timeIntervalSince1970 * 1000).rounded()
        guard (try? await c.request("ping", ["clientSentAt": .number(sent)], timeout: .seconds(5))) != nil,
              connection === c else { return }
        let elapsed = ContinuousClock.now - start
        latencyMs = Int((Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15).rounded())
    }

    func sendHeartbeat() {
        guard let c = connection else { return }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let params: [String: JSONValue] = [
            "deviceType": "mobile",
            "focusedAgentId": focusedAgentId.map(JSONValue.string) ?? .null,
            "focusedTerminalId": focusedTerminalId.map(JSONValue.string) ?? .null,
            "lastActivityAt": .string(iso.string(from: lastActivityAt)),
            "appVisible": .bool(appVisible && frontmost),
            "appVisibilityChangedAt": .string(iso.string(from: visibilityChangedAt)),
        ]
        Task { try? await c.send("client_heartbeat", params) }
    }
}
