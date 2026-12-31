import Foundation
import Observation
import PaseoKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Ids are only unique within one host, so everything cross-machine is keyed by serverId too.
struct AgentRef: Hashable, Codable, Sendable {
    let serverId: String
    let agentId: String
}

struct WorkspaceRef: Hashable, Codable, Sendable {
    let serverId: String
    let workspaceId: String
}

/// What the detail pane shows.
enum Destination: Hashable, Codable, Sendable {
    case agent(AgentRef)
    /// A workspace showing a non-agent tab (terminal, changes, files, draft).
    case workspace(WorkspaceRef)
    /// New chat; the workspace is picked in the draft (defaults to the last used one).
    case newChat
    case projects
    case history
    case schedules
    case usage
    case overview
    /// The Strength Architect inbox (Mac only).
    case inbox
    /// The Strength Architect seats: each seat's session, plans, workers and mail (Mac only).
    case seats
}

/// One tab in a workspace. Official: workspace-tabs/model.ts (no split panes yet).
enum WorkspaceTab: Hashable, Codable, Sendable {
    case agent(String)
    case terminal(String)
    case changes
    case files
    /// One file, by absolute path on the host.
    case file(String)
    /// A web page (usually a workspace service), by URL.
    case browser(String)
    /// New agent being composed in this workspace.
    case draft(String)
    /// A provider-internal subagent (e.g. Claude's Task tool) of an agent, read-only.
    case subagent(parent: String, id: String)

    /// Files, web pages, changes and the file tree form the documents group, drawn after the sessions.
    var isDocument: Bool {
        switch self {
        case .file, .browser, .changes, .files: true
        case .agent, .terminal, .draft, .subagent: false
        }
    }

    /// The tabs `Close documents` removes: single files and web pages, which pile up as they are opened.
    var closesWithDocuments: Bool {
        switch self {
        case .file, .browser: true
        default: false
        }
    }
}

/// A workspace's tabs in the order they are drawn, sessions before documents, and the one in front.
struct WorkspaceTabStrip: Equatable {
    var tabs: [WorkspaceTab]
    var selected: WorkspaceTab?
}

/// One remembered order per workspace; the session and document groups are derived from it, so the stored shape
/// is unchanged.
struct WorkspaceTabState: Codable, Sendable {
    var order: [WorkspaceTab] = []
    var selected: WorkspaceTab?
}

enum SidebarSort: String, CaseIterable, Codable {
    case updated, created, manual

    /// "最近活动" orders by the last prompt (falling back to updates), which keeps rows from jumping while agents work.
    /// "手动" keeps the order the user dragged projects and workspaces into (official sidebar-order-store).
    var label: String {
        switch self {
        case .updated: String(localized: "最近活动", bundle: AppBuild.resources)
        case .created: String(localized: "创建时间", bundle: AppBuild.resources)
        case .manual: String(localized: "手动（拖动排序）", bundle: AppBuild.resources)
        }
    }
}

struct ReviewComment: Identifiable, Hashable {
    let id = UUID()
    let path: String
    /// Line number on the new side (or the old side for removed lines).
    let line: Int
    let removed: Bool
    let snippet: String
    var text: String

    var location: String { path + ":" + String(line) + (removed ? "（删除的行）" : "") }
}

enum SidebarGrouping: String, CaseIterable, Codable {
    case project, status

    var label: String { self == .project ? String(localized: "按项目", bundle: AppBuild.resources) : String(localized: "按状态", bundle: AppBuild.resources) }
}

enum SidebarTab: String { case karkhana, sessions }

/// One sidebar group: a project on one machine (or a status, or the pinned section), with its top-level sessions.
struct SessionGroup: Identifiable, Equatable {
    enum Kind: Equatable { case project, pinned, status(StatusBucket) }
    /// One workspace row: the session it opens, its machine, and the most urgent status among its sessions.
    struct Row: Equatable {
        var ref: AgentRef { AgentRef(serverId: serverId, agentId: agent.id) }
        let serverId: String
        let agent: Agent
        let bucket: StatusBucket
    }
    let id: String
    let serverId: String
    let name: String
    let hostLabel: String
    var kind: Kind = .project
    /// Most recently active workspace of a project group: its icon, and where 「+」 starts a session.
    var workspace: Workspace?
    /// The project descriptor supplies icon metadata. For a group without live sessions, 「+」 opens a workspace in it.
    var project: Project?
    /// One row per workspace (official sidebar): the session it opens, its machine (status/pinned groups mix machines),
    /// and the most urgent status among the workspace's sessions.
    var rows: [Row] = []
    var holdsSeats = false
    var isKarkhana: Bool { holdsSeats || id == "discussions" }

    func rowKey(_ row: Row) -> String {
        if isKarkhana { return row.serverId + "|chat:" + row.agent.id }
        return AppModel.rowKey(serverId: row.serverId, agent: row.agent)
    }
    var agents: [Agent] { rows.map(\.agent) }
    var bucket: StatusBucket { rows.map(\.bucket).min() ?? .done }
}

/// What the sidebar draws, derived from every visible host's sessions. Each lookup is keyed so a row finds its own
/// entry without a scan.
struct SidebarContent: Equatable {
    var groups: [SessionGroup] = []
    /// The projectKey merge table, "serverId|project name" → group name.
    var autoAliases: [String: String] = [:]
    /// Each workspace's top-level sessions, oldest first, by "serverId|workspaceId".
    var workspaceSessions: [String: [Agent]] = [:]
    /// Each session's second line, by "serverId|agentId"; a session with nothing underneath has none.
    var activities: [String: SessionActivity] = [:]
    /// The sessions finished unread under each row, by row key.
    var unread: [String: [AgentRef]] = [:]
    /// Where each project group's 「+」 starts a session, one per machine, the group's own machine first; by group id.
    var newSessionTargets: [String: [NewSessionTarget]] = [:]
    /// Each machine's project that a project group's 「Edit project」 names, by group id.
    var editableProjects: [String: [EditableProject]] = [:]
    /// What the hidden projects took out of the groups, for the line that says so.
    var hidden = Hidden()
    /// Every project the sidebar can show, hidden or not, by name: the Projects menus list these.
    var projects: [ProjectEntry] = []

    struct Hidden: Equatable {
        /// Hidden projects that exist; an id stored for a project that has gone is not counted.
        var projects = 0
        /// Rows left out because their project is hidden whose sessions wait on him (`AppModel.isWaiting`).
        var needsYou = 0
    }

    /// A project group by its id ("project:" + group name) and the name it shows.
    struct ProjectEntry: Equatable, Identifiable {
        let id: String
        let name: String
    }

    /// One machine's place to start a session in a project group: its most recent workspace of the group, else its
    /// project of the same name, whose main directory gets a workspace.
    struct NewSessionTarget: Equatable {
        let serverId: String
        let workspace: Workspace?
        let project: Project?
    }

    struct EditableProject: Equatable {
        let serverId: String
        let project: Project
    }
}

/// The phone's auxiliary worker list and discussion root lookup use the seats' projects.
struct SeatSidebarFilter: Equatable {
    /// The inbox's host, where the seats run.
    let serverId: String
    let seatIds: Set<String>
    /// The projects of the seats' workspaces on that host.
    let projectIds: Set<String>

    /// The seats' projects from the inbox's seat list and the host's sessions; nil when no seat has a session there.
    static func make(serverId: String, seatIds: Set<String>, agents: [String: Agent],
                     workspaces: [String: Workspace]) -> SeatSidebarFilter? {
        var projectIds: Set<String> = []
        for id in seatIds {
            guard let workspace = agents[id]?.workspaceId.flatMap({ workspaces[$0] }), !workspace.projectId.isEmpty else { continue }
            projectIds.insert(workspace.projectId)
        }
        guard !projectIds.isEmpty else { return nil }
        return SeatSidebarFilter(serverId: serverId, seatIds: seatIds, projectIds: projectIds)
    }

    /// Whether the session is in the seats' project on their host.
    func holds(_ agent: Agent, on serverId: String, workspaces: [String: Workspace]) -> Bool {
        guard serverId == self.serverId, let workspace = agent.workspaceId.flatMap({ workspaces[$0] }) else { return false }
        return projectIds.contains(workspace.projectId)
    }

    func hides(_ agent: Agent, on serverId: String, workspaces: [String: Workspace]) -> Bool {
        guard serverId == self.serverId else { return false }
        if seatIds.contains(agent.id) { return true }
        return agent.parentAgentId != nil && holds(agent, on: serverId, workspaces: workspaces)
    }
}

@MainActor @Observable
final class AppModel {
    private(set) var hosts: [HostStore] = []
    var destination: Destination? {
        didSet {
            pendingSidebarOpen = nil
            activatedRowID = nil
            sidebarReveal = nil
            // A poll loop reads faster while its page is in front: wake it to take the new period.
            if oldValue != destination { StallRecorder.shared.noteDestination(destination) }
            if (oldValue == .inbox) != (destination == .inbox) { inbox.wake.wake() }
            if (oldValue == .seats) != (destination == .seats) { seats.wake.wake() }
            scheduleNavigationSave()
            if let last = messageReturnPath.last, destination != .agent(last.target) { messageReturnPath.removeAll() }
            navigationChanged()
        }
    }
    /// Re-derives the followed sidebar and tab strips in the same change as a navigation: both depend on the page
    /// in front and the selected tabs, and a value one task turn behind would draw the window twice.
    @ObservationIgnored let navigationRefresh = DerivationRefresh()
    /// Set while a navigation action writes the tabs and the page in front, so it re-derives once, at its end.
    @ObservationIgnored private var navigationActions = 0

    private func navigationChanged() {
        if navigationActions == 0 { navigationRefresh() }
    }

    /// Runs a navigation action that writes several of its inputs, then re-derives once.
    private func navigating(_ action: () -> Void) {
        navigationActions += 1
        action()
        navigationActions -= 1
        navigationChanged()
    }
    private(set) var usageAgent: AgentRef?
    /// Mail with the seats, from the `sa-inbox` plugin on the host that has it.
    let inbox = InboxModel()
    /// The inbox list's groups, derived by `followInboxGroups()` while the inbox is on screen.
    var inboxGroups = InboxGroups()
    /// Tests' fake `sa-inbox` plugin, used in place of the inbox host's connection.
    @ObservationIgnored var inboxClientForTests: InboxClient?
    /// The seats' readout, from the same plugin as the inbox.
    let seats = SeatsModel()
    /// Where the Mac's single-key navigation is: the focused pane and each list's highlighted row.
    let keyboard = KeyboardNavigation()
    /// The Seats page's blocks, derived by `followSeatsPage()` while the page is on screen.
    var seatsPage = SeatsPageContent()
    /// The inbox loop is waiting for a host to list the plugin.
    @ObservationIgnored var watchingInboxPlugins = false
    /// The explorer's Docs tree of each workspace shown, kept for the app's run so its checkouts and expansion
    /// survive switching tabs. Each is a store a view observes; the dictionary itself is not.
    @ObservationIgnored var workspaceDocsTrees: [WorkspaceRef: FileTree] = [:]
    /// The window-held loops: each runs once while any main window is open.
    @ObservationIgnored let inboxLoop = WindowLoop()
    @ObservationIgnored let seatsLoop = WindowLoop()
    @ObservationIgnored let runningAgentLoop = WindowLoop()
    /// Sessions waiting on him on every host, for the Dock badge and the menu bar: kept by the main window while
    /// one is open, nil while none is. A view reads it through `waitingSessionCount`.
    private(set) var waitingCount: Int?
    @ObservationIgnored let waitingCountLoop = WindowLoop()
    /// The sidebar's content while a sidebar keeps it; nil while none does. A view reads it through `sidebar`.
    struct SidebarLists: Equatable {
        var content: SidebarContent
        var seatLabels: [AgentRef: String]
        var sessionsBadge: String
        var noMatches: Bool
        var navigation: [NavSidebarRow]
        var shortcuts: [String: Int]
    }

    struct CollapsedWorkshopGroup: Equatable {
        var viewedChat: SessionGroup.Row?
        var waitingCount = 0
        var firstWaitingChat: AgentRef?
    }

    struct SidebarPresentation: Equatable {
        let lists: SidebarLists
        let collapsedWorkshopGroups: [String: CollapsedWorkshopGroup]
        fileprivate let parkedProjectChats: Set<AgentRef>
    }

    private var keptSidebar: SidebarPresentation?
    // Workspace tabs read only the parked project chat IDs, even while the sidebar publishes other changes.
    private var keptParkedProjectChats: Set<AgentRef>?
    var sidebarContent: SidebarContent? { keptSidebar?.lists.content }
    var sidebarPresentation: SidebarPresentation { keptSidebar ?? makeSidebarPresentation() }
    var sidebarLists: SidebarLists { sidebarPresentation.lists }
    /// The content's project list, kept apart so the Projects menus read only it: a session's status changing gives
    /// an equal list, which this skips, so the menus do not run again. Nil while no sidebar keeps the content.
    private(set) var keptSidebarProjects: [SidebarContent.ProjectEntry]?
    @ObservationIgnored let sidebarLoop = WindowLoop()
    /// What the whole-table derivations cost the main thread, for the log.
    @ObservationIgnored let derivationCost = DerivationCost()

    var zeroSubHosts: [HostStore] { hosts.filter(\.hasZeroSub) }

    func openUsage() {
        guard !zeroSubHosts.isEmpty else { return }
        if case .usage = destination { return }
        if case .agent(let ref) = destination {
            usageAgent = ref
        } else {
            usageAgent = nil
        }
        destination = .usage
    }

    /// nil = all hosts.
    var hostFilter: String? {
        didSet { AppDefaults.store.set(hostFilter, forKey: "hostFilter") }
    }
    /// 手动排序：项目分组的顺序（SessionGroup.id），以及每个项目里工作区行的顺序（rowKey），只存在本机（同官方）。
    /// Setting either is a change he made (a drag, choosing manual order) and redraws the sidebar. Rows the sidebar
    /// derivation sees for the first time are remembered at the end by `rememberManualOrder`, which notifies
    /// nothing: they are already drawn in that place, so the derivation that remembered them does not run again.
    var projectOrder: [String] {
        get { _ = manualOrderChanges; return rememberedProjectOrder }
        set { rememberedProjectOrder = newValue; manualOrderChanges += 1 }
    }
    var workspaceOrder: [String: [String]] {
        get { _ = manualOrderChanges; return rememberedWorkspaceOrder }
        set { rememberedWorkspaceOrder = newValue; manualOrderChanges += 1 }
    }
    @ObservationIgnored private var rememberedProjectOrder: [String] = AppDefaults.store.stringArray(forKey: "sidebar.projectOrder") ?? [] {
        didSet { AppDefaults.store.set(rememberedProjectOrder, forKey: "sidebar.projectOrder") }
    }
    @ObservationIgnored private var rememberedWorkspaceOrder: [String: [String]] = (AppDefaults.store.dictionary(forKey: "sidebar.workspaceOrder") as? [String: [String]]) ?? [:] {
        didSet { AppDefaults.store.set(rememberedWorkspaceOrder, forKey: "sidebar.workspaceOrder") }
    }
    /// Counts his changes to the manual order; reading either order observes it.
    private var manualOrderChanges = 0
    /// 侧栏一行（一个工作区，或没有工作区的会话）在手动排序里的标识。
    nonisolated static func rowKey(serverId: String, agent: Agent) -> String { serverId + ":" + (agent.workspaceId ?? "agent:" + agent.id) }

    var sort: SidebarSort = .updated {
        didSet { AppDefaults.store.set(sort.rawValue, forKey: "sidebarSort") }
    }
    var grouping: SidebarGrouping = SidebarGrouping(rawValue: AppDefaults.store.string(forKey: "sidebarGrouping") ?? "") ?? .project {
        didSet { AppDefaults.store.set(grouping.rawValue, forKey: "sidebarGrouping") }
    }
    private var selectedSidebarTab: SidebarTab?
    private var sessionsSearch = ""
    private var karkhanaSearch = ""

    var sidebarTab: SidebarTab {
        get { selectedSidebarTab ?? (inbox.rememberedHostId != nil || inbox.isShown ? .karkhana : .sessions) }
        set {
            pendingSidebarOpen = nil
            if sidebarTab != newValue {
                keyboard.sidebarRow = nil
                activatedRowID = nil
                sidebarReveal = nil
            }
            guard selectedSidebarTab != newValue else { return }
            selectedSidebarTab = newValue
            AppDefaults.store.set(newValue.rawValue, forKey: "sidebar.tab")
            navigationChanged()
        }
    }

    var search: String {
        get { sidebarTab == .karkhana ? karkhanaSearch : sessionsSearch }
        set {
            if sidebarTab == .karkhana { karkhanaSearch = newValue }
            else { sessionsSearch = newValue }
        }
    }

    /// Lowercased label names; "" means "unlabelled". Empty set = no filter.
    var labelFilter: Set<String> = []
    /// Bumped when a sidebar row is tapped; on iPhone it shows the content page even if the destination did not change.
    var revealDetail = 0
    /// Projects merged by hand across machines when their names differ ("Acme web app" on one machine is
    /// "web-app" on another): "serverId|project name" → the sidebar group it joins. Local to this app.
    var projectAliases: [String: String] = (AppDefaults.store.dictionary(forKey: "projectAliases") as? [String: String]) ?? [:] {
        didSet { AppDefaults.store.set(projectAliases, forKey: "projectAliases") }
    }
    /// 侧边栏里展开了子会话的行（顶层行用 rowKey，子会话行用 "serverId|agentId"），本机记住
    var expandedSessionRows: Set<String> = Set(AppDefaults.store.stringArray(forKey: "expandedSessionRows") ?? []) {
        didSet { AppDefaults.store.set(Array(expandedSessionRows), forKey: "expandedSessionRows") }
    }
    /// Sidebar groups (`SessionGroup.id`) shown collapsed, kept across launches. Read from the stored value once,
    /// when the model is made; the sidebar draws it and keyboard navigation skips the rows it hides. Changed only
    /// through the functions below, so an equal value writes nothing.
    private(set) var collapsedGroups: Set<String> = Set(AppDefaults.store.stringArray(forKey: "sidebar.collapsed") ?? []) {
        didSet { AppDefaults.store.set(collapsedGroups.sorted(), forKey: "sidebar.collapsed") }
    }

    func setCollapsedGroups(_ groups: Set<String>) {
        if collapsedGroups != groups { collapsedGroups = groups }
    }

    func toggleGroupCollapsed(_ id: String) {
        if collapsedGroups.contains(id) { collapsedGroups.remove(id) } else { collapsedGroups.insert(id) }
    }

    func expandGroup(_ id: String) {
        if collapsedGroups.contains(id) { collapsedGroups.remove(id) }
    }

    /// Project groups (`SessionGroup.id`) the sidebar leaves out; nothing in them is removed or archived, and every
    /// other list still shows them. Kept on this Mac only.
    var hiddenProjects: Set<String> = Set(AppDefaults.store.stringArray(forKey: "sidebar.hiddenProjects") ?? []) {
        didSet { AppDefaults.store.set(hiddenProjects.sorted(), forKey: "sidebar.hiddenProjects") }
    }
    /// Messages waiting for the current turn to end, per agent (client-side, like the official queue track).
    var queue: [String: [QueuedMessage]] = [:]

    /// Unsent composer text per agent, kept across switching sessions and relaunches.
    @ObservationIgnored private(set) var composerDrafts: [String: String] = AppDefaults.store.dictionary(forKey: "composerDrafts") as? [String: String] ?? [:]
    @ObservationIgnored private var draftSaveTask: Task<Void, Never>?
    @ObservationIgnored private var draftsDirty = false
    /// Each recently opened session's display caches and reading position, as many per host as the host keeps timelines.
    @ObservationIgnored let sessionDisplayCaches = SessionDisplayCaches()

    func readingState(for ref: AgentRef) -> TimelineReadingState {
        sessionDisplayCaches.readingState(for: ref)
    }

    func saveDraft(_ text: String, for agentId: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard composerDrafts[agentId] != (trimmed.isEmpty ? nil : text) else { return }
        if trimmed.isEmpty { composerDrafts[agentId] = nil } else { composerDrafts[agentId] = text }
        draftsDirty = true
        draftSaveTask?.cancel()
        draftSaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.flushDrafts()
        }
    }

    func flushDrafts() {
        draftSaveTask?.cancel()
        draftSaveTask = nil
        guard draftsDirty else { return }
        AppDefaults.store.set(composerDrafts, forKey: "composerDrafts")
        draftsDirty = false
    }

    @ObservationIgnored private var navigationSaveTask: Task<Void, Never>?
    @ObservationIgnored private var navigationDirty = false
    /// How many times the page and the tabs have been written to defaults.
    @ObservationIgnored private(set) var navigationWrites = 0

    /// The page in front and every workspace's tabs are encoded and written once changes stop for 350 ms, as
    /// composer drafts are, instead of on every change.
    private func scheduleNavigationSave() {
        navigationDirty = true
        navigationSaveTask?.cancel()
        navigationSaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.flushNavigation()
        }
    }

    func flushNavigation() {
        navigationSaveTask?.cancel()
        navigationSaveTask = nil
        guard navigationDirty else { return }
        AppDefaults.store.set(try? JSONEncoder().encode(destination), forKey: "destination")
        AppDefaults.store.set(try? JSONEncoder().encode(tabState), forKey: "workspaceTabs")
        navigationDirty = false
        navigationWrites += 1
    }

    /// Writes everything still waiting on a debounce: before the app quits or goes to the background.
    func flushPendingWrites() {
        flushDrafts()
        flushNavigation()
        inbox.flushSavedList()
    }
    /// Which settings page opens next (0 通用, 1 机器).
    var settingsTab = 0

    /// Review comments on diff lines per checkout directory, sent to an agent together as feedback.
    var reviewComments: [String: [ReviewComment]] = [:]

    /// Settings the next new-agent draft starts from (/new, /clear, profiles).
    struct DraftPreset {
        var provider: String
        var model: String?
        var thinking: String?
        var modeId: String?
    }
    var draftPreset: DraftPreset?

    /// Pending fork: the next new chat carries this context and copies the source agent's config.
    var forkDraft: ForkDraft?

    struct ForkDraft {
        let title: String
        let attachment: JSONValue
        let provider: String
        let model: String?
        let thinking: String?
        let modeId: String?
        /// Forked "into a new workspace": the new-chat page opens the worktree picker.
        var newWorkspace = false
    }

    /// Official: hooks/use-fork-agent.ts — a draft carrying the chat history, in a new tab or for a new workspace.
    func startFork(from ref: AgentRef, attachment: JSONValue, newWorkspace: Bool) {
        guard let a = agent(ref) else { return }
        forkDraft = ForkDraft(title: a.displayTitle, attachment: attachment, provider: a.provider, model: a.model,
                              thinking: a.thinkingOptionId, modeId: a.currentModeId, newWorkspace: newWorkspace)
        guard let w = workspace(of: ref) else { destination = .newChat; return }
        let ws = WorkspaceRef(serverId: ref.serverId, workspaceId: w.id)
        if newWorkspace {
            draftWorkspace = ws
            destination = .newChat
        } else {
            select(.draft(UUID().uuidString), in: ws)
        }
    }
    /// Workspace a new chat goes into; remembered across launches.
    var draftWorkspace: WorkspaceRef? {
        didSet { AppDefaults.store.set(try? JSONEncoder().encode(draftWorkspace), forKey: "draftWorkspace") }
    }

    static let hostsKey: String = {
        #if DEBUG
        // 截图 / 演示：PASEO_HOSTS_KEY=<名字> 用单独的钥匙串条目存机器列表，不读也不覆盖日常用的那份
        if let k = ProcessInfo.processInfo.environment["PASEO_HOSTS_KEY"], !k.isEmpty { return "hosts.v1." + k }
        #endif
        if AppDefaults.isTesting { return "hosts.v1.testing" }
        return "hosts.v1"
    }()
    private let clientId: String
    private let appVersion = AppBuild.version ?? "0.1.0"
    private let launch: StallRecorder
    private static let hostKeychainQueue = DispatchQueue(label: "paseo.host-keychain", qos: .userInitiated)
    @ObservationIgnored private var savedHostsLoad: Task<Void, Never>?
    /// The saved hosts have been read. Until then an empty host list means nothing, so no page offers to add one.
    private(set) var savedHostsApplied = false
    @ObservationIgnored private var networkPathRecovery: NetworkPathRecovery?

    private struct StoredHost: Codable, Sendable {
        var label: String
        var offer: PairingOffer
    }

    #if DEBUG
    /// 隔离性能测试只注入内存状态，不读取钥匙串或启动连接。
    init(testHosts: [HostStore]) {
        launch = .shared
        clientId = "sidebar-performance-test"
        hosts = testHosts
        savedHostsApplied = true
        for host in testHosts { followSessions(of: host) }
    }
    #endif

    init(launch: StallRecorder = .shared) {
        self.launch = launch
        defer { launch.launch(.modelBuilt) }
        #if DEBUG && PASEO_REPLAY
        if let replay = DebugStreamReplay.loadIfRequested() {
            clientId = "isolated-replay"
            hosts = [replay.host]
            savedHostsApplied = true
            followSessions(of: replay.host)
            sort = .manual
            grouping = .project
            projectOrder = ["project:对照项目", "project:回放项目"]
            workspaceOrder = [:]
            projectAliases = [:]
            hostFilter = nil
            destination = .agent(AgentRef(serverId: replay.host.id, agentId: "replay"))
            return
        }
        #endif
        // Stable across launches: the daemon resumes the logical session by clientId.
        if let id = AppDefaults.store.string(forKey: "clientId") {
            clientId = id
        } else {
            clientId = "cid_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            AppDefaults.store.set(clientId, forKey: "clientId")
        }
        let d = AppDefaults.store
        // Every launch opens on the inbox. The page in front is still written as it changes; a session left open
        // keeps its tabs and is a click away in the sidebar.
        selectedSidebarTab = d.string(forKey: "sidebar.tab").flatMap(SidebarTab.init(rawValue:))
        destination = .inbox
        inbox.remember(hostId: d.string(forKey: Self.inboxHostKey))
        inbox.sort = InboxSort(rawValue: d.string(forKey: InboxModel.sortKey) ?? "") ?? .newest
        if let data = d.data(forKey: "workspaceTabs"), let t = try? JSONDecoder().decode([String: WorkspaceTabState].self, from: data) {
            tabState = t
        }
        if let data = d.data(forKey: "draftWorkspace") { draftWorkspace = try? JSONDecoder().decode(WorkspaceRef.self, from: data) }
        hostFilter = d.string(forKey: "hostFilter")
        sort = SidebarSort(rawValue: d.string(forKey: "sidebarSort") ?? "") ?? .updated
    }

    deinit {
        savedHostsLoad?.cancel()
    }

    /// Windows and notification actions share a read. The model owns it across window lifetimes.
    func loadSavedHosts(
        read: @escaping @Sendable (String, StallRecorder) -> Data? = { Keychain.load($0, launch: $1) }
    ) async {
        guard !savedHostsApplied else { return }
        if savedHostsLoad == nil {
            launch.launch(.hosts)
            let account = Self.hostsKey
            savedHostsLoad = Task { [weak self, launch] in
                let (stored, developmentSeed): ([StoredHost], Data?) = await withCheckedContinuation { continuation in
                    Self.hostKeychainQueue.async {
                        launch.launch(.keychainLoad)
                        let saved = read(account, launch)
                        let developmentSeed = saved == nil ? Keychain.readDevelopmentSeed(account, launch: launch) : nil
                        launch.keychainLoaded()
                        let stored = (saved ?? developmentSeed).flatMap { try? JSONDecoder().decode([StoredHost].self, from: $0) }
                        continuation.resume(returning: (stored ?? [], developmentSeed))
                    }
                }
                guard let self, !Task.isCancelled else { return }
                if let id = self.inbox.rememberedHostId, stored.contains(where: { $0.offer.serverId == id }) {
                    await self.inbox.restoreSavedList()
                }
                self.applySavedHosts(stored, developmentSeed: developmentSeed)
                self.savedHostsLoad = nil
            }
        }
        await savedHostsLoad?.value
    }

    private func applySavedHosts(_ stored: [StoredHost], developmentSeed: Data?) {
        hosts = stored.map { makeStore($0.offer, label: $0.label) }
        savedHostsApplied = true
        launch.launch(.hostsLoaded)

        if let developmentSeed {
            let account = Self.hostsKey
            Self.hostKeychainQueue.async { Keychain.seedDevelopmentHosts(developmentSeed, account: account) }
        }
        #if DEBUG
        // Seed an environment-provided pairing only after the saved list is available.
        let environment = ProcessInfo.processInfo.environment
        if !AppDefaults.isTesting, let link = environment["PASEO_PAIRING"], !link.isEmpty,
           let offer = try? PairingOffer.parse(link), host(offer.serverId) == nil {
            let label = environment["PASEO_LABEL"] ?? "本机"
            hosts.append(makeStore(offer, label: label.isEmpty ? Self.unnamedHost : label))
            persist(inBackground: true)
        }
        #endif
    }

    // MARK: Waiting sessions

    /// Top-level sessions that need input, failed, or finished unread, on every host. Walks every host's sessions.
    func makeWaitingCount() -> Int {
        hosts.reduce(0) { n, h in
            n + h.agents.values.filter { $0.archivedAt == nil && !h.isNested($0) && Self.isWaiting($0.bucket) }.count
        }
    }

    static func isWaiting(_ bucket: StatusBucket) -> Bool {
        bucket == .needsInput || bucket == .failed || bucket == .attention
    }

    /// The count the main window keeps current, else counted now: the menu bar label still shows it with no main
    /// window open.
    var waitingSessionCount: Int { waitingCount ?? makeWaitingCount() }

    /// The main window's `.task` holds this for the window's life. Every main window shares one loop; the count is
    /// derived once per change of a session, and an unchanged count notifies no view.
    func runWaitingCount() async {
        await waitingCountLoop.hold { [weak self] in
            guard let self else { return }
            await followDerivation(self.makeWaitingCount, cost: self.derivationCost) { self.waitingCount = $0 }
            self.waitingCount = nil
        }
    }

    // MARK: Sidebar

    private struct Partition {
        var sessions: [String: [Agent]] = [:]
        var rootProjects: [String: Set<String>] = [:]
        var discussions: [SessionGroup.Row] = []
        var projects: [SessionGroup.Row] = []
        var labels: [AgentRef: String] = [:]
        var parkedProjectChats: Set<AgentRef> = []
        var badge = ""
    }

    private static func workshopPath(_ path: String) -> Bool {
        path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).contains("strengtharchitect")
    }

    private func eligible(_ agent: Agent, on host: HostStore) -> Bool {
        agent.archivedAt == nil && !agent.isScheduledRun && !agent.isBackground && !host.isNested(agent)
            && !WorkerNaming.isWorkerTitle(agent.title)
            && agent.workspaceId.flatMap { host.workspaces[$0]?.isBackground } != true
    }

    private func hasKarkhanaRoot(_ agent: Agent, on host: HostStore) -> Bool {
        if let id = agent.workspaceId, let workspace = host.workspaces[id], Self.workshopPath(workspace.projectRootPath) {
            return true
        }
        return Self.workshopPath(agent.cwd)
    }

    private func isCurrentSeatChat(_ agent: Agent, on host: HostStore) -> Bool {
        inbox.hostId == host.id && !agent.id.isEmpty && inbox.seatAgentIds.contains(agent.id)
    }

    private func isPreviousSeatChat(_ agent: Agent, on host: HostStore) -> Bool {
        inbox.hostId == host.id && inbox.previousSeatAgentIds.contains(agent.id)
    }

    private func parkedProjectChat(of seat: InboxSeat, on host: HostStore) -> String? {
        guard seat.state == "paused", (seat.agentId ?? "").isEmpty else { return nil }
        // The registry lists earlier chats oldest first.
        return seat.previousAgentIds?.last { id in
            guard !inbox.seatAgentIds.contains(id), let agent = host.agents[id] else { return false }
            return eligible(agent, on: host) && !WorkerNaming.isMaintenanceTitle(agent.title)
        }
    }

    private func belongsToKarkhana(_ agent: Agent, on host: HostStore, parkedProjectChats: Set<AgentRef>? = nil) -> Bool {
        if isCurrentSeatChat(agent, on: host) { return true }
        if isPreviousSeatChat(agent, on: host) {
            if let chats = parkedProjectChats ?? keptParkedProjectChats {
                return chats.contains(AgentRef(serverId: host.id, agentId: agent.id))
            }
            return inbox.list.seats.contains { parkedProjectChat(of: $0, on: host) == agent.id }
        }
        return hasKarkhanaRoot(agent, on: host)
    }

    private static func sidebarActivityDate(_ agent: Agent) -> Date {
        agent.updatedAt ?? agent.lastUserMessageAt ?? agent.createdAt ?? .distantPast
    }

    /// Classify before any Sessions filter. The displayed directory also covers saved and offline mail.
    private func partition() -> Partition {
        var result = Partition()
        var names: [String: Set<String>] = [:]
        let paused = String(localized: "Paused", bundle: AppBuild.resources)
        for seat in inbox.list.seats {
            let label = seat.state == "paused" ? seat.name + " · " + paused : seat.name
            for case let id? in [seat.agentId, seat.coordinatorAgentId] where !id.isEmpty {
                names[id, default: []].insert(label)
            }
        }

        let query = karkhanaSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        for host in hosts {
            let isInboxHost = host.id == inbox.hostId
            var parkedLabels: [String: Set<String>] = [:]
            if isInboxHost {
                // Pick before applying the sidebar search.
                for seat in inbox.list.seats {
                    guard let id = parkedProjectChat(of: seat, on: host) else { continue }
                    parkedLabels[id, default: []].insert(seat.name + " · " + paused)
                    result.parkedProjectChats.insert(AgentRef(serverId: host.id, agentId: id))
                }
            }
            for project in host.projects.values where Self.workshopPath(project.rootPath) {
                result.rootProjects[host.id, default: []].insert(project.id)
            }
            for workspace in host.workspaces.values where Self.workshopPath(workspace.projectRootPath) {
                result.rootProjects[host.id, default: []].insert(workspace.projectId)
            }
            for agent in host.agents.values where eligible(agent, on: host) {
                let current = isCurrentSeatChat(agent, on: host)
                let previous = !current && isPreviousSeatChat(agent, on: host)
                let discussion = !current && !previous && hasKarkhanaRoot(agent, on: host)
                let parked = isInboxHost ? parkedLabels[agent.id] : nil
                if !current && !discussion {
                    result.sessions[host.id, default: []].append(agent)
                    switch agent.bucket {
                    case .needsInput, .failed: result.badge = "!"
                    case .attention where result.badge.isEmpty: result.badge = "•"
                    default: break
                    }
                }

                guard sidebarTab == .karkhana, current || discussion || parked != nil,
                      !WorkerNaming.isMaintenanceTitle(agent.title) else { continue }
                let workspace = agent.workspaceId.flatMap { host.workspaces[$0] }
                let ref = AgentRef(serverId: host.id, agentId: agent.id)
                let label = isInboxHost ? (names[agent.id] ?? parked)?.sorted {
                    $0.localizedStandardCompare($1) == .orderedAscending
                }.joined(separator: ", ") : nil
                guard query.isEmpty || agent.displayTitle.localizedCaseInsensitiveContains(query)
                    || label?.localizedCaseInsensitiveContains(query) == true
                    || workspace?.title?.localizedCaseInsensitiveContains(query) == true
                    || workspace?.name.localizedCaseInsensitiveContains(query) == true else { continue }
                let row = SessionGroup.Row(serverId: host.id, agent: agent, bucket: agent.bucket)
                if let label {
                    result.labels[ref] = label
                    result.projects.append(row)
                } else {
                    result.discussions.append(row)
                }
            }
        }
        return result
    }

    func makeSidebar() -> SidebarContent { makeSidebarPresentation().lists.content }

    private func makeSidebarPresentation() -> SidebarPresentation {
        let split = partition()
        let auto = autoProjectAliases
        let all = groups(auto: auto, split: split)

        // Every project the groups could show, hidden or not: each visible machine's projects and each row's project.
        var names = Set<String>()
        for h in visibleHosts {
            for project in h.projects.values where split.rootProjects[h.id]?.contains(project.id) != true { names.insert(groupName(h.id, project.displayName, auto: auto)) }
        }
        var rowProject: [String: String] = [:]
        for group in all {
            if case .project = group.kind { names.insert(group.name); continue }
            for row in group.rows {
                guard let h = host(row.serverId) else { continue }
                let name = groupName(h.id, projectName(of: row.agent, in: h), auto: auto)
                rowProject[row.serverId + "|" + row.agent.id] = name
                names.insert(name)
            }
        }
        let projects = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { SidebarContent.ProjectEntry(id: "project:" + $0, name: $0) }

        // Leave out hidden project groups, and hidden projects' rows in the pinned and status groups.
        var shown: [SessionGroup] = []
        var hidden = SidebarContent.Hidden()
        hidden.projects = projects.filter { hiddenProjects.contains($0.id) }.count
        for group in all {
            if case .project = group.kind {
                if hiddenProjects.contains(group.id) {
                    hidden.needsYou += group.rows.filter { Self.isWaiting($0.bucket) }.count
                } else {
                    shown.append(group)
                }
                continue
            }
            var kept = group
            kept.rows = []
            for row in group.rows {
                let project = rowProject[row.serverId + "|" + row.agent.id].map { "project:" + $0 }
                if let project, hiddenProjects.contains(project) {
                    if Self.isWaiting(row.bucket) { hidden.needsYou += 1 }
                } else {
                    kept.rows.append(row)
                }
            }
            if !kept.rows.isEmpty { shown.append(kept) }
        }

        var content = SidebarContent(autoAliases: auto)
        content.projects = projects
        if sidebarTab == .sessions {
            content.groups = shown
            content.hidden = hidden
            content.workspaceSessions = sidebarSessionIndex(split)
            addProjectActions(to: &content, split: split)
        } else {
            let discussions = split.discussions.sorted { a, b in
                let first = Self.sidebarActivityDate(a.agent)
                let second = Self.sidebarActivityDate(b.agent)
                if first != second { return first > second }
                return (a.serverId, a.agent.id) < (b.serverId, b.agent.id)
            }
            let seats = split.projects.sorted { a, b in
                let first = split.labels[AgentRef(serverId: a.serverId, agentId: a.agent.id)] ?? ""
                let second = split.labels[AgentRef(serverId: b.serverId, agentId: b.agent.id)] ?? ""
                let order = first.localizedStandardCompare(second)
                return order == .orderedSame ? a.agent.id < b.agent.id : order == .orderedAscending
            }
            content.groups = [
                SessionGroup(id: "discussions", serverId: "", name: String(localized: "Discussions", bundle: AppBuild.resources),
                             hostLabel: "", rows: discussions),
                SessionGroup(id: "seats", serverId: "", name: String(localized: "Projects", bundle: AppBuild.resources),
                             hostLabel: "", rows: seats, holdsSeats: true)
            ]
        }
        // Only the active list should redraw when a question or background task changes.
        var active: [String: [Agent]] = [:]
        for group in content.groups {
            for row in group.rows {
                let children = row.agent.workspaceId.flatMap { content.workspaceSessions[row.serverId + "|" + $0] }
                active[row.serverId, default: []].append(contentsOf: children ?? [row.agent])
            }
        }
        content.activities = sidebarActivityIndex(active)
        content.unread = Self.sidebarUnread(groups: content.groups, sessions: content.workspaceSessions)
        let rows = navigationRows(in: content)
        let shortcuts = Dictionary(rows.prefix(9).enumerated().map { ($0.element.id, $0.offset + 1) },
                                   uniquingKeysWith: { first, _ in first })
        let empty = content.groups.allSatisfy { $0.rows.isEmpty }
        let lists = SidebarLists(content: content, seatLabels: sidebarTab == .karkhana ? split.labels : [:],
                                sessionsBadge: split.badge, noMatches: empty && !search.isEmpty,
                                navigation: rows, shortcuts: shortcuts)
        return SidebarPresentation(lists: lists, collapsedWorkshopGroups: collapsedWorkshopGroups(in: content.groups),
                                   parkedProjectChats: split.parkedProjectChats)
    }

    private func collapsedWorkshopGroups(in groups: [SessionGroup]) -> [String: CollapsedWorkshopGroup] {
        guard sidebarTab == .karkhana, search.isEmpty else { return [:] }
        var result: [String: CollapsedWorkshopGroup] = [:]
        for group in groups where collapsedGroups.contains(group.id) {
            var collapsed = CollapsedWorkshopGroup()
            for row in group.rows {
                if destination == .agent(row.ref) { collapsed.viewedChat = row }
                if Self.isWaiting(row.bucket) {
                    collapsed.waitingCount += 1
                    if collapsed.firstWaitingChat == nil { collapsed.firstWaitingChat = row.ref }
                }
            }
            result[group.id] = collapsed
        }
        return result
    }

    /// Fills in where each project group can start a session and which projects it can edit. Each machine's
    /// projects are indexed by group name once, so a group looks its own up.
    private func addProjectActions(to content: inout SidebarContent, split: Partition) {
        let hosts = visibleHosts
        var projectsByGroup: [String: [String: Project]] = [:]
        for h in hosts {
            var byGroup: [String: Project] = [:]
            for project in h.projects.values where split.rootProjects[h.id]?.contains(project.id) != true {
                let name = groupName(h.id, project.displayName, auto: content.autoAliases)
                if byGroup[name] == nil { byGroup[name] = project }
            }
            projectsByGroup[h.id] = byGroup
        }

        for group in content.groups {
            guard case .project = group.kind else { continue }
            let ordered = hosts.sorted { a, b in a.id == group.serverId && b.id != group.serverId }
            content.newSessionTargets[group.id] = ordered.compactMap { h in
                let workspace = group.rows.filter { $0.serverId == h.id }
                    .compactMap { r in r.agent.workspaceId.flatMap { h.workspaces[$0] } }
                    .max { ($0.activityAt ?? .distantPast) < ($1.activityAt ?? .distantPast) }
                let project = projectsByGroup[h.id]?[group.name]
                guard workspace != nil || project != nil else { return nil }
                return SidebarContent.NewSessionTarget(serverId: h.id, workspace: workspace, project: project)
            }
            content.editableProjects[group.id] = hosts.compactMap { h in
                projectsByGroup[h.id]?[group.name].map { SidebarContent.EditableProject(serverId: h.id, project: $0) }
            }
        }
    }

    /// What the sidebar draws: kept by the sidebar on screen, else made now. The sidebar's first pass, before its
    /// task has run, makes it once in `body`.
    var sidebar: SidebarContent { sidebarContent ?? makeSidebar() }

    /// The sidebar's `.task` holds this while it is on screen; every window's sidebar shares one loop. The content
    /// is derived once per change of anything it reads, and an equal result notifies nothing, so an update to a
    /// session the sidebar does not show, a ⌘ press or a drag hover does not run the derivation in a `body`.
    func runSidebar() async {
        await sidebarLoop.hold { [weak self] in
            guard let self else { return }
            await followDerivation(self.makeSidebarPresentation, refresh: self.navigationRefresh, cost: self.derivationCost) { presentation in
                self.keptParkedProjectChats = presentation.parkedProjectChats
                self.keptSidebar = presentation
                self.keptSidebarProjects = presentation.lists.content.projects
                guard self.sidebarTab == .sessions else { return }
                // Writes only the unobserved remembered order, so it starts no derivation.
                self.rememberManualOrder(presentation.lists.content.groups)
            }
            self.keptParkedProjectChats = nil
            self.keptSidebar = nil
            self.keptSidebarProjects = nil
        }
    }

    /// Every project the sidebar can show, for the Projects menus: kept by the sidebar on screen, else made now.
    var sidebarProjects: [SidebarContent.ProjectEntry] { keptSidebarProjects ?? makeSidebar().projects }

    var visibleHosts: [HostStore] { hosts.filter { hostFilter == nil || $0.id == hostFilter } }

    /// Changes whenever a host connects or drops; pages use it to reload once connections are up.
    var connectionKey: String { hosts.filter { $0.state == .connected }.map(\.id).sorted().joined(separator: ",") }

    /// Workspaces grouped by (machine, project), most recently active group first; each workspace is one row
    /// and its sessions are tabs inside it, like the official sidebar.
    /// Pinned workspaces first (official "Pinned" section), then by project or by status.
    var groups: [SessionGroup] { groups(auto: autoProjectAliases, split: partition()) }

    private func groups(auto: [String: String], split: Partition) -> [SessionGroup] {
        let query = sessionsSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let hosts = visibleHosts
        var matched: [(HostStore, Agent)] = []
        var workspaceSessions: [String: [String: [Agent]]] = [:]
        // 每台机器只扫描一次；原先每个工作区都重扫所有会话和子任务，数据量大时接近平方增长。
        for h in hosts {
            for a in split.sessions[h.id] ?? [] {
                if let workspace = a.workspaceId { workspaceSessions[h.id, default: [:]][workspace, default: []].append(a) }
                let workspace = a.workspaceId.flatMap { h.workspaces[$0] }
                if matchesLabels(a, in: h) && (query.isEmpty || a.displayTitle.localizedCaseInsensitiveContains(query)
                    || workspace?.title?.localizedCaseInsensitiveContains(query) == true
                    || workspace?.name.localizedCaseInsensitiveContains(query) == true) {
                    matched.append((h, a))
                }
            }
        }
        typealias Row = (host: HostStore, agent: Agent, bucket: StatusBucket, key: Date)
        var collapsed: [Row] = []
        for (_, list) in Dictionary(grouping: matched, by: { $0.0.id + ":" + ($0.1.workspaceId ?? "agent:" + $0.1.id) }) {
            let h = list[0].0
            let pick = representative(list.map(\.1), host: h)
            // Status and order come from all the workspace's live sessions, not only the ones matching the search.
            let all = pick.workspaceId.flatMap { workspaceSessions[h.id]?[$0] } ?? [pick]
            collapsed.append((h, pick, Self.rowBucket(all), all.map { sortKey($0) }.max() ?? sortKey(pick)))
        }
        collapsed.sort { $0.key > $1.key }
        let rowsOf = { (list: [Row]) in list.map { SessionGroup.Row(serverId: $0.host.id, agent: $0.agent, bucket: $0.bucket) } }
        let pinned = collapsed.filter { r in r.agent.workspaceId.flatMap { r.host.workspaces[$0]?.pinnedAt } != nil }
        let rest = collapsed.filter { r in r.agent.workspaceId.flatMap { r.host.workspaces[$0]?.pinnedAt } == nil }
        let multiHost = hosts.count > 1
        var out: [SessionGroup] = []
        switch grouping {
        case .project:
            // Same-named projects on different machines are one group (official single list); rows keep their machine.
            // Insertion order follows `rest`, which is already newest first.
            var order: [String] = []
            var byProject: [String: [Row]] = [:]
            for r in rest {
                let key = groupName(r.host.id, projectName(of: r.agent, in: r.host), auto: auto)
                if byProject[key] == nil { order.append(key) }
                byProject[key, default: []].append(r)
            }
            for key in order {
                let list = byProject[key]!
                // The most recently active workspace decides the icon and where 「+」 starts a session.
                let latest = list.compactMap { r in r.agent.workspaceId.flatMap { r.host.workspaces[$0] }.map { (r.host, $0) } }
                    .max { ($0.1.activityAt ?? .distantPast) < ($1.1.activityAt ?? .distantPast) }
                let h = latest?.0 ?? list[0].host
                let project = latest.flatMap { $0.0.projects[$0.1.projectId] }
                let machines = Set(list.map(\.host.id))
                out.append(SessionGroup(id: "project:" + key, serverId: h.id, name: key, hostLabel: machines.count > 1 ? "" : h.label,
                                        workspace: latest?.1, project: project, rows: rowsOf(list)))
            }
            // Every other project, like the official sidebar, after the active ones and by name.
            if query.isEmpty && labelFilter.isEmpty {
                let shown = Set(out.map(\.id))
                var idle: [String: [(HostStore, Project)]] = [:]
                for h in hosts {
                    for project in h.projects.values where split.rootProjects[h.id]?.contains(project.id) != true && !shown.contains("project:" + groupName(h.id, project.displayName, auto: auto)) {
                        idle[groupName(h.id, project.displayName, auto: auto), default: []].append((h, project))
                    }
                }
                for name in idle.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
                    let list = idle[name]!
                    out.append(SessionGroup(id: "project:" + name, serverId: list[0].0.id, name: name,
                                            hostLabel: list.count > 1 ? "" : list[0].0.label, project: list[0].1))
                }
            }
        case .status:
            let names: [StatusBucket: String] = [.needsInput: String(localized: "需要输入", bundle: AppBuild.resources), .failed: String(localized: "失败", bundle: AppBuild.resources), .running: String(localized: "运行中", bundle: AppBuild.resources), .attention: String(localized: "待查看", bundle: AppBuild.resources), .done: String(localized: "已完成", bundle: AppBuild.resources)]
            let byBucket = Dictionary(grouping: rest) { $0.bucket }
            for b in byBucket.keys.sorted() {
                let list = (byBucket[b] ?? []).sorted { $0.key > $1.key }
                out.append(SessionGroup(id: "status:" + b.rawValue, serverId: list[0].host.id, name: names[b] ?? b.rawValue,
                                        hostLabel: multiHost ? String(localized: "全部主机", bundle: AppBuild.resources) : list[0].host.label, kind: .status(b), rows: rowsOf(list)))
            }
        }
        if sort == .manual, case .project = grouping {
            out = out.map { g in
                var g = g
                g.rows = Self.manualOrder(g.rows, order: workspaceOrder[g.id] ?? []) { Self.rowKey(serverId: $0.serverId, agent: $0.agent) }
                return g
            }
            out = Self.manualOrder(out, order: projectOrder) { $0.id }
        }
        if !pinned.isEmpty {
            out.insert(SessionGroup(id: "pinned", serverId: pinned[0].host.id, name: String(localized: "置顶", bundle: AppBuild.resources), hostLabel: "", kind: .pinned,
                                    rows: rowsOf(pinned)), at: 0)
        }
        return out
    }

    /// 手动排序保留已记录的位置，新增项目 / 工作区追加到末尾。
    static func manualOrder<T>(_ items: [T], order: [String], key: (T) -> String) -> [T] {
        guard !order.isEmpty else { return items }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let fresh = items.filter { rank[key($0)] == nil }
        let placed = items.filter { rank[key($0)] != nil }.sorted { rank[key($0)]! < rank[key($1)]! }
        return placed + fresh
    }

    /// 记住新出现的行，避免下一次新建会话又按创建时间重排这些行。
    /// The sidebar derivation calls this with the groups it just made. A row not yet in the order is drawn after
    /// every placed one, which is where this appends it, so the groups it was given stay exactly as they are; it
    /// changes no observed state, and the derivation does not run again because of it.
    func rememberManualOrder(_ groups: [SessionGroup]) {
        guard sort == .manual, grouping == .project else { return }
        let projects = groups.filter { if case .project = $0.kind { true } else { false } }
        let knownProjects = Set(rememberedProjectOrder)
        let addedProjects = projects.map(\.id).filter { !knownProjects.contains($0) }
        if !addedProjects.isEmpty { rememberedProjectOrder += addedProjects }
        var orders = rememberedWorkspaceOrder
        for group in projects {
            let knownRows = Set(orders[group.id] ?? [])
            let addedRows = group.rows.map { Self.rowKey(serverId: $0.serverId, agent: $0.agent) }
                .filter { !knownRows.contains($0) }
            if !addedRows.isEmpty { orders[group.id, default: []] += addedRows }
        }
        if orders != rememberedWorkspaceOrder { rememberedWorkspaceOrder = orders }
    }

    /// 把 id 移到 target 的位置（往下拖放在 target 后面，往上拖放在前面），返回新顺序。
    static func moved(_ list: [String], _ id: String, to target: String) -> [String]? {
        guard id != target, let from = list.firstIndex(of: id), let to = list.firstIndex(of: target) else { return nil }
        var l = list
        l.remove(at: from)
        let t = l.firstIndex(of: target)!
        l.insert(id, at: from < to ? t + 1 : t)
        return l
    }

    private var projectGroups: [SessionGroup] { groups.filter { if case .project = $0.kind { true } else { false } } }

    /// 第一次切到手动排序前，把眼前的顺序（项目和每个项目里的工作区）原样记下来，切换后除了被拖的那个，其他都不动。
    func selectSort(_ value: SidebarSort) {
        if value == .manual { freezeOrderForManual() } else { sort = value }
    }

    private func freezeOrderForManual() {
        guard sort != .manual else { return }
        let current = projectGroups
        projectOrder = current.map(\.id) + projectOrder.filter { id in !current.contains { $0.id == id } }
        for g in current { workspaceOrder[g.id] = g.rows.map { Self.rowKey(serverId: $0.serverId, agent: $0.agent) } }
        sort = .manual
    }

    /// 拖动项目分组，并切到手动排序。
    func moveProject(_ id: String, to target: String) {
        freezeOrderForManual()
        let visible = projectGroups.map(\.id)
        guard let order = Self.moved(visible, id, to: target) else { return }
        // 保留当前没显示（比如被筛选掉）的项目原来的位置信息
        projectOrder = order + projectOrder.filter { !order.contains($0) }
    }

    /// 拖动同一项目里的工作区行，并切到手动排序。
    func moveWorkspace(_ key: String, to target: String, inGroup groupId: String) {
        freezeOrderForManual()
        guard let g = groups.first(where: { $0.id == groupId }) else { return }
        let visible = g.rows.map { Self.rowKey(serverId: $0.serverId, agent: $0.agent) }
        guard let order = Self.moved(visible, key, to: target) else { return }
        workspaceOrder[groupId] = order + (workspaceOrder[groupId] ?? []).filter { !order.contains($0) }
    }

    /// Status of a workspace row: the most urgent of its sessions, where a session that waits for input or is
    /// running also counts when only one of its subagents (nested Paseo sessions or provider subagents such as
    /// Claude's Task tool) does — a parent idling while its children work is still running.
    /// A row's status: the most urgent of its sessions' own latest turns. Workers and provider subagents never
    /// change it; what they are doing shows on the row's second line.
    static func rowBucket(_ sessions: [Agent]) -> StatusBucket {
        sessions.map(\.bucket).min() ?? .done
    }

    /// The second line of every session that has one, keyed `serverId|agentId`: its running and waiting workers,
    /// background tasks and question. An inbox seat's line carries only its question. Built once per sidebar update,
    /// so a row with nothing underneath costs one lookup when it scrolls in.
    func sidebarActivityIndex(_ active: [String: [Agent]]? = nil) -> [String: SessionActivity] {
        let workers = SessionChildren.countsByParent(hosts.map {
            SessionChildren.HostSummaries(serverId: $0.id, summaries: Array($0.childSummaries.values), pendingArchive: $0.pendingArchive)
        })
        var out: [String: SessionActivity] = [:]
        for h in hosts {
            let seats = inbox.hostId == h.id ? inbox.seatAgentIds : []
            let agents = active.map { $0[h.id] ?? [] } ?? Array(h.agents.values)
            for a in agents where a.archivedAt == nil {
                let key = h.id + "|" + a.id
                let providerSubagents = h.providerSubagents[a.id] == nil ? [] : h.providerSubagents(of: a.id)
                let activity = SessionActivity.of(a, serverId: h.id, workerCounts: workers, providerSubagents: providerSubagents,
                                                  backgroundTasks: h.backgroundWorkCount(of: a.id), isInboxSeat: seats.contains(a.id))
                if !activity.isEmpty { out[key] = activity }
            }
        }
        return out
    }

    /// Composer pills are reserved for sessions without a sidebar row.
    func sidebarListsSession(_ agentId: String, on host: HostStore) -> Bool {
        guard let agent = host.agent(agentId) else { return false }
        return eligible(agent, on: host)
    }

    /// The auxiliary project sessions screen includes workers reached through Seats.
    func seatSidebarFilter() -> SeatSidebarFilter? {
        guard let host = inboxHost else { return nil }
        let seatIds = inbox.seatAgentIds
        guard !seatIds.isEmpty else { return nil }
        return SeatSidebarFilter.make(serverId: host.id, seatIds: seatIds, agents: host.agents, workspaces: host.workspaces)
    }

    /// One session's workers, from the same child summaries and counts the sidebar index uses.
    func workerCounts(of agentId: String, on host: HostStore) -> SessionChildren.Counts {
        var counts = SessionChildren.Counts()
        for h in hosts {
            for child in h.childSummaries.values where child.parentAgentId == agentId
                && (child.parentServerId ?? h.id) == host.id && !h.pendingArchive.contains(child.id) {
                counts.add(status: child.status, bucket: child.bucket)
            }
        }
        for sub in host.providerSubagents(of: agentId) { counts.add(sub) }
        return counts
    }

    /// 按 projectKey 自动合并的表（"serverId|项目名" → 组名），规则见 ProjectGrouping（对齐官方，worktree 并入主仓库）。
    var autoProjectAliases: [String: String] {
        var members: [ProjectGrouping.Member] = []
        for h in hosts {
            // 项目根目录就是某个 worktree 工作区的目录 → 这是手动 git worktree add 出来的项目；
            // Paseo 自己建的 worktree 和主仓库同一个 projectId、根目录是主仓库，不会被误判
            let worktreeRoots = Set(h.workspaces.values.filter { $0.kind == "worktree" }.map { $0.projectId + "\u{1}" + $0.directory })
            var seen = Set<String>()
            for p in h.projects.values where seen.insert(p.id).inserted {
                members.append(.init(serverId: h.id, projectId: p.id, name: p.displayName, rootPath: p.rootPath, projectKey: p.projectKey,
                                     isWorktree: worktreeRoots.contains(p.id + "\u{1}" + p.rootPath)))
            }
            for w in h.workspaces.values where !w.projectId.isEmpty && !w.projectDisplayName.isEmpty && seen.insert(w.projectId).inserted {
                members.append(.init(serverId: h.id, projectId: w.projectId, name: w.projectDisplayName, rootPath: w.projectRootPath,
                                     projectKey: w.projectKey, isWorktree: worktreeRoots.contains(w.projectId + "\u{1}" + w.projectRootPath)))
            }
        }
        return ProjectGrouping.autoAliases(members)
    }

    /// 侧边栏下钻用：每个工作区里的子会话（同一工作区的各个顶层会话，即工作区的标签页），按创建先后排。
    /// 子任务（会话派出去的子代理）和计划任务的运行会话不算；它们由各自的专用入口展示。
    /// 整个侧栏算一次往下传（"serverId|工作区 id" → 会话），每行查表。
    func sidebarSessionIndex() -> [String: [Agent]] { sidebarSessionIndex(partition()) }

    private func sidebarSessionIndex(_ split: Partition) -> [String: [Agent]] {
        var out: [String: [Agent]] = [:]
        for h in visibleHosts {
            for a in split.sessions[h.id] ?? [] {
                guard let ws = a.workspaceId else { continue }
                out[h.id + "|" + ws, default: []].append(a)
            }
        }
        for k in out.keys { out[k]!.sort { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) } }
        return out
    }

    /// The sidebar group a machine's project belongs to: a manual merge first, then the projectKey merge, else its own name.
    func groupName(_ serverId: String, _ projectName: String) -> String {
        groupName(serverId, projectName, auto: autoProjectAliases)
    }

    func groupName(_ serverId: String, _ projectName: String, auto: [String: String]) -> String {
        if let manual = projectAliases[serverId + "|" + projectName] { return manual }
        guard let a = auto[serverId + "|" + projectName] else { return projectName }
        // 自动并入的组如果整体被手动合并到别的组，新出现的成员（比如新的一批 worktree）也跟过去
        let followed = projectAliases.keys.sorted().first { $0.split(separator: "|", maxSplits: 1).last.map(String.init) == a }
        return followed.flatMap { projectAliases[$0] } ?? a
    }

    /// The (machine, project name) pairs shown in a project group.
    func projectMembers(_ groupName: String) -> [(serverId: String, name: String)] {
        let auto = autoProjectAliases
        var out: [(String, String)] = []
        for h in hosts {
            var names = Set(h.projects.values.map(\.displayName))
            names.formUnion(h.agents.values.map { projectName(of: $0, in: h) })
            for n in names where self.groupName(h.id, n, auto: auto) == groupName { out.append((h.id, n)) }
        }
        return out
    }

    /// Merges one project group into another (all its machines' projects follow).
    func mergeProject(_ source: String, into target: String) {
        guard source != target else { return }
        var aliases = projectAliases
        for m in projectMembers(source) { aliases[m.serverId + "|" + m.name] = target }
        // Anything that pointed at the source now points at the target.
        for (k, v) in aliases where v == source { aliases[k] = target }
        projectAliases = aliases
    }

    /// Undoes manual merges into a group: every project shows under its own name again.
    func unmergeProject(_ group: String) {
        projectAliases = projectAliases.filter { $0.value != group }
    }

    /// The session a workspace row opens: the one being viewed, else the workspace's selected tab, else the most recent.
    private func representative(_ list: [Agent], host: HostStore) -> Agent {
        if case .agent(let r) = destination, r.serverId == host.id, let hit = list.first(where: { $0.id == r.agentId }) { return hit }
        if let ws = list[0].workspaceId, case .agent(let id)? = tabState[host.id + ":" + ws]?.selected,
           let hit = list.first(where: { $0.id == id }) { return hit }
        return list.max { sortKey($0) < sortKey($1) }!
    }

    /// New session in a project without live sessions: reuse its main-directory workspace, else open one (official).
    func startSession(in project: Project, host: HostStore) async throws {
        var wsId = host.workspaces.values.first { $0.projectId == project.id && $0.directory == project.rootPath }?.id
        if wsId == nil {
            (wsId, _) = try await host.createWorkspace(source: ["kind": "directory", "path": .string(project.rootPath),
                                                                "projectId": .string(project.id)])
        }
        guard let wsId else { throw HostStore.ActionError.rejected(String(localized: "没有拿到工作区", bundle: AppBuild.resources)) }
        select(.draft(UUID().uuidString), in: WorkspaceRef(serverId: host.id, workspaceId: wsId))
    }

    /// Opens a sidebar row: a workspace opens on its last selected tab (official), a session without one opens directly.
    func openRow(_ ref: AgentRef) {
        markSessionOpen(ref)
        SessionSwitchTrace.begin(ref.agentId, cachedRows: host(ref.serverId)?.timelines[ref.agentId]?.rows.count ?? 0)
        defer { SessionSwitchTrace.mark(ref.agentId, "navigationSet") }
        // iPhone: the sidebar is its own page, so tapping the row already shown must still go back to it.
        revealDetail += 1
        guard let w = workspace(of: ref) else { open(ref, recordOpen: false); return }
        let ws = WorkspaceRef(serverId: ref.serverId, workspaceId: w.id)
        // A mixed workspace can still be focused on an isolated project chat.
        if let focused = focusedChat(ws), isKarkhanaTab(.agent(focused), in: ws) {
            open(ref, recordOpen: false)
            return
        }
        if currentWorkspace == ws { return }
        if let tab = tabState[key(ws)]?.selected, tabs(ws).contains(tab) {
            if case .agent(let agent) = tab {
                if agent != ref.agentId { SessionOpenPhases.retarget(host: ref.serverId, agent: agent) }
            } else {
                SessionOpenPhases.retarget(host: ref.serverId, agent: nil)
            }
            select(tab, in: ws, recordOpen: false)
        } else {
            open(ref, recordOpen: false)
        }
    }

    private func matchesLabels(_ a: Agent, in h: HostStore) -> Bool {
        guard !labelFilter.isEmpty else { return true }
        let labels = a.workspaceId.flatMap { h.workspaces[$0]?.labels } ?? []
        if labels.isEmpty { return labelFilter.contains("") }
        return labels.contains { labelFilter.contains($0.lowercased()) }
    }

    /// All label names across hosts, for the sidebar filter.
    var allLabels: [WorkspaceLabel] {
        var seen = Set<String>()
        return hosts.flatMap(\.labels).filter { seen.insert($0.id).inserted }.sorted { $0.name < $1.name }
    }

    private func sortKey(_ a: Agent?) -> Date? {
        guard let a else { return nil }
        return sort == .updated ? (a.lastUserMessageAt ?? a.updatedAt ?? a.createdAt) : a.createdAt   // .created 与 .manual 的基准都用创建时间，不随活动跳动
    }

    private func sortKey(_ a: Agent) -> Date { sortKey(Optional(a)) ?? .distantPast }

    func projectName(of agent: Agent, in host: HostStore) -> String {
        if let ws = agent.workspaceId, let w = host.workspaces[ws], !w.projectDisplayName.isEmpty { return w.projectDisplayName }
        let last = (agent.cwd as NSString).lastPathComponent
        return last.isEmpty ? "其他" : last
    }

    func workspace(_ ref: WorkspaceRef) -> Workspace? { host(ref.serverId)?.workspaces[ref.workspaceId] }

    func workspace(of ref: AgentRef) -> Workspace? {
        guard let id = agent(ref)?.workspaceId else { return nil }
        return host(ref.serverId)?.workspaces[id]
    }

    /// Default workspace for a new chat: the remembered one, else the current session's, else the most active.
    var defaultDraftWorkspace: WorkspaceRef? {
        if let d = draftWorkspace, workspace(d) != nil { return d }
        if case .agent(let r) = destination, let w = workspace(of: r) { return WorkspaceRef(serverId: r.serverId, workspaceId: w.id) }
        let all = visibleHosts.flatMap { h in h.workspaces.values.map { (h.id, $0) } }
        return all.max { ($0.1.activityAt ?? .distantPast) < ($1.1.activityAt ?? .distantPast) }
            .map { WorkspaceRef(serverId: $0.0, workspaceId: $0.1.id) }
    }

    var messageReturnPath: [(source: AgentRef, target: AgentRef)] = []

    func openMessageSender(_ ref: AgentRef) {
        if case .agent(let source) = destination, source != ref {
            messageReturnPath.append((source, ref))
        }
        open(ref)
        revealDetail += 1
    }

    var messageReturnSource: AgentRef? {
        guard let last = messageReturnPath.last, destination == .agent(last.target) else { return nil }
        return last.source
    }

    func returnToMessageSource() {
        guard let source = messageReturnSource else { return }
        messageReturnPath.removeLast()
        readingState(for: source).restoreOnNextAppearance = true
        open(source)
    }

    func open(_ ref: AgentRef) {
        open(ref, recordOpen: true)
    }

    private func markSessionOpen(_ ref: AgentRef) {
        let click = SuspendingClock.now
        SessionOpenPhases.begin(host: ref.serverId, agent: ref.agentId, at: click, footprintMB: SessionOpenPhases.footprintMB())
    }

    private func open(_ ref: AgentRef, recordOpen: Bool) {
        if recordOpen { markSessionOpen(ref) }
        navigating {
            if let w = workspace(of: ref) {
                let ws = WorkspaceRef(serverId: ref.serverId, workspaceId: w.id)
                if lastChat[ws] != ref.agentId { lastChat[ws] = ref.agentId }
                var state = tabState[key(ws)] ?? WorkspaceTabState()
                if !state.order.contains(.agent(ref.agentId)) { state.order.append(.agent(ref.agentId)) }
                state.selected = .agent(ref.agentId)
                tabState[key(ws)] = state
            }
            destination = .agent(ref)
        }
    }

    // MARK: Workspace tabs

    /// Opens a provider subagent in a tab of its parent's workspace, like the official app.
    func openProviderSubagent(serverId: String, parentAgentId: String, subagentId: String) {
        guard let w = workspace(of: AgentRef(serverId: serverId, agentId: parentAgentId)) else { return }
        select(.subagent(parent: parentAgentId, id: subagentId), in: WorkspaceRef(serverId: serverId, workspaceId: w.id))
    }

    /// Line to jump to per open file tab (absolute path), from links like `Foo.swift:42`.
    var fileLines: [String: Int] = [:]
    private var fileReturnTabs: [String: [String: WorkspaceTab]] = [:]

    /// Opens a file from a reply link in its own tab.
    func openFile(_ absolutePath: String, line: Int?, in ws: WorkspaceRef) {
        if let selected = selectedTab(ws) {
            switch selected {
            case .agent, .subagent: fileReturnTabs[key(ws), default: [:]][absolutePath] = selected
            default: break
            }
        }
        fileLines[absolutePath] = line
        select(.file(absolutePath), in: ws)
    }

    func returnTabForFile(_ path: String, in ws: WorkspaceRef) -> WorkspaceTab? {
        let available = tabs(ws)
        if let origin = fileReturnTabs[key(ws)]?[path] {
            // 历史中的已归档会话切到文件后不在标签列表里，但仍可回到它的历史页面。
            if case .agent(let id) = origin, host(ws.serverId)?.agents[id]?.archivedAt != nil { return origin }
            if available.contains(origin) { return origin }
        }
        return available.first { if case .agent = $0 { true } else { false } }
    }

    /// Agents being archived and terminals being killed, hidden until the host confirms.
    var closingTabs: Set<WorkspaceTab> = []

    /// 刚归档的会话或工作区（关标签时空闲会话不确认就归档，同官方；侧栏左滑也是）：窗口底部显示几秒「已归档 [撤销]」。
    struct UndoArchive: Equatable {
        /// 一起归档的会话；归档工作区时是它下面当时还在的顶层会话。
        let refs: [AgentRef]
        /// 归档的是整个工作区时有值。
        var workspace: WorkspaceRef?
        let title: String
        /// 撤销后打开会话（关标签、历史里归档时是）；侧栏归档撤销后留在原地。
        var open = true
        let id = UUID()
    }
    var undoArchive: UndoArchive?

    func offerUndoArchive(_ ref: AgentRef, title: String, open: Bool = true) {
        offerUndo(UndoArchive(refs: [ref], title: title, open: open))
    }

    func offerUndoArchiveWorkspace(_ ws: WorkspaceRef, agents: [AgentRef], title: String) {
        offerUndo(UndoArchive(refs: agents, workspace: ws, title: title, open: false))
    }

    private func offerUndo(_ item: UndoArchive) {
        undoArchive = item
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.undoArchive == item { self?.undoArchive = nil }
        }
    }

    func performUndoArchive(_ u: UndoArchive) async {
        guard let ws = u.workspace else {
            if let ref = u.refs.first { await unarchiveAndRestore(ref, open: u.open) }
            return
        }
        guard let host = host(ws.serverId) else { return }
        // 新 daemon 一个请求搞定：取消进行中的归档或恢复工作区，再取消归档当时一起归档的会话。
        if host.supportsWorkspaceArchiveUndo {
            do { try await host.undoWorkspaceArchive(ws.workspaceId); return } catch {
                AppLog.shared.record("归档", "撤销工作区归档失败：\(error.localizedDescription)，改用逐个恢复")
            }
        }
        for ref in u.refs { try? await host.unarchive(ref.agentId) }
        // 工作区里没有会话时也要恢复工作区本身；有会话时等它们回来再看工作区是否还缺。
        for _ in 0..<20 where host.workspaces[ws.workspaceId] == nil && u.refs.contains(where: { host.agents[$0.agentId].map { $0.archivedAt != nil } ?? true }) {
            try? await Task.sleep(for: .milliseconds(150))
        }
        if host.workspaces[ws.workspaceId] == nil,
           (try? await host.inspectWorkspaceRecovery(ws.workspaceId))?["kind"]?.stringValue == "recoverable" {
            try? await host.restoreWorkspace(ws.workspaceId)
        }
    }

    /// 取消归档会话；它所在的工作区也被归档了就一起恢复（refresh_agent_request 对新客户端不恢复工作区，
    /// 工作区留在归档状态的话官方客户端看不到这个会话）。open 为 true 时恢复后打开它。
    func unarchiveAndRestore(_ ref: AgentRef, open: Bool) async {
        guard let host = host(ref.serverId) else { return }
        try? await host.unarchive(ref.agentId)
        for _ in 0..<20 where host.agents[ref.agentId] == nil { try? await Task.sleep(for: .milliseconds(150)) }
        let ws = host.agents[ref.agentId]?.workspaceId
        if let ws, host.workspaces[ws] == nil {
            let state = try? await host.inspectWorkspaceRecovery(ws)
            if state?["kind"]?.stringValue == "recoverable" {
                try? await host.restoreWorkspace(ws)
            }
        }
        if open { self.open(ref) }
    }

    /// Per workspace ("serverId:workspaceId"), remembered across launches.
    var tabState: [String: WorkspaceTabState] = [:] {
        didSet {
            scheduleNavigationSave()
            navigationChanged()
        }
    }
    /// The tab strip of each workspace a view shows, derived by `followTabStrip`.
    private(set) var tabStrips: [WorkspaceRef: WorkspaceTabStrip] = [:]
    /// How many views follow each workspace's strip.
    @ObservationIgnored private var tabStripFollowers: [WorkspaceRef: Int] = [:]

    private func key(_ ws: WorkspaceRef) -> String { ws.serverId + ":" + ws.workspaceId }

    /// The workspace the detail pane shows, if any.
    var currentWorkspace: WorkspaceRef? {
        switch destination {
        case .agent(let r): workspace(of: r).map { WorkspaceRef(serverId: r.serverId, workspaceId: $0.id) }
        case .workspace(let w): w
        default: nil
        }
    }

    /// Documents retain their chat context in memory only.
    private var lastChat: [WorkspaceRef: String] = [:]

    private func focusedChat(_ ws: WorkspaceRef) -> String? {
        guard let host = host(ws.serverId) else { return nil }
        if case .agent(let ref) = destination, ref.serverId == ws.serverId,
           host.agents[ref.agentId]?.workspaceId == ws.workspaceId { return ref.agentId }
        if case .agent(let id) = tabState[key(ws)]?.selected, host.agents[id]?.workspaceId == ws.workspaceId,
           host.agents[id]?.archivedAt == nil { return id }
        if let id = lastChat[ws], host.agents[id]?.workspaceId == ws.workspaceId,
           host.agents[id]?.archivedAt == nil { return id }
        return nil
    }

    func isKarkhanaTab(_ tab: WorkspaceTab, in ws: WorkspaceRef) -> Bool {
        guard case .agent(let id) = tab, let host = host(ws.serverId), let agent = host.agent(id),
              agent.workspaceId == ws.workspaceId else { return false }
        return isKarkhanaTab(agent, on: host)
    }

    private func isKarkhanaTab(_ agent: Agent, on host: HostStore, parkedProjectChats: Set<AgentRef>? = nil) -> Bool {
        if sidebarTab == .sessions && isPreviousSeatChat(agent, on: host) && !isCurrentSeatChat(agent, on: host) {
            return false
        }
        return eligible(agent, on: host) && belongsToKarkhana(agent, on: host, parkedProjectChats: parkedProjectChats)
    }

    /// Closing project and discussion tabs leaves the chats live, including their attention state.
    func closeKarkhanaTabs(_ tabs: [WorkspaceTab], in ws: WorkspaceRef) {
        let removed = Set(tabs.filter { isKarkhanaTab($0, in: ws) })
        guard !removed.isEmpty else { return }
        navigating {
            var state = tabState[key(ws)] ?? WorkspaceTabState()
            state.order.removeAll { removed.contains($0) }
            if let selected = state.selected, removed.contains(selected) { state.selected = nil }
            tabState[key(ws)] = state
            if lastChat[ws] != nil { lastChat[ws] = nil }
            if inbox.isShown { openSeats() } else { destination = nil }
        }
    }

    /// Apply the same chat scope to remembered tabs and newly discovered sessions.
    func tabs(_ ws: WorkspaceRef) -> [WorkspaceTab] {
        guard let host = host(ws.serverId) else { return [] }
        let terminals = host.terminals[ws.workspaceId]
        let focus = focusedChat(ws)
        // Remembered tabs and discovered chats share one lookup when the sidebar is hidden.
        let parkedProjectChats: Set<AgentRef>?
        if sidebarTab == .karkhana, inbox.hostId == host.id, !inbox.previousSeatAgentIds.isEmpty {
            parkedProjectChats = keptParkedProjectChats ?? Set(inbox.list.seats.lazy.compactMap { seat in
                self.parkedProjectChat(of: seat, on: host).map { AgentRef(serverId: host.id, agentId: $0) }
            })
        } else {
            parkedProjectChats = nil
        }
        let isolated = focus.flatMap { host.agent($0) }.map {
            isKarkhanaTab($0, on: host, parkedProjectChats: parkedProjectChats)
        } ?? false
        func showChat(_ id: String) -> Bool {
            guard let agent = host.agents[id], agent.workspaceId == ws.workspaceId else { return false }
            if id == focus { return true }
            return !isolated && agent.archivedAt == nil && !agent.isScheduledRun && !WorkerNaming.isWorkerTitle(agent.title)
                && !isKarkhanaTab(agent, on: host, parkedProjectChats: parkedProjectChats)
        }
        var result = (tabState[key(ws)]?.order ?? []).filter { tab in
            if closingTabs.contains(tab) { return false }
            return switch tab {
            case .agent(let id): showChat(id)
            case .terminal(let id): terminals.map { $0.contains { $0.id == id } } ?? true
            case .subagent(let parent, _): host.agents[parent].map { $0.archivedAt == nil } ?? false
            default: true
            }
        }

        // Direct links can arrive before the workspace. Include their exact target even for an orphan.
        if let focus, !result.contains(.agent(focus)), !closingTabs.contains(.agent(focus)),
           let agent = host.agent(focus), isolated || agent.isSubagent || agent.isScheduledRun
            || WorkerNaming.isWorkerTitle(agent.title) || agent.archivedAt != nil {
            result.append(.agent(focus))
        }
        if !isolated {
            let roots = host.agents.values.filter {
                $0.workspaceId == ws.workspaceId && !$0.isSubagent && !$0.isScheduledRun && !WorkerNaming.isWorkerTitle($0.title)
                    && showChat($0.id)
            }.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
            for a in roots where !result.contains(.agent(a.id)) && !closingTabs.contains(.agent(a.id)) {
                result.append(.agent(a.id))
            }
        }
        for t in terminals ?? [] where !result.contains(.terminal(t.id)) && !closingTabs.contains(.terminal(t.id)) { result.append(.terminal(t.id)) }
        // 以前替换草稿时留下的重复标签（已存进 tabState），按首次出现去重。
        var seen = Set<WorkspaceTab>()
        let unique = result.filter { seen.insert($0).inserted }
        return unique.filter { !$0.isDocument } + unique.filter { $0.isDocument }
    }

    func selectedTab(_ ws: WorkspaceRef) -> WorkspaceTab? { selectedTab(ws, in: tabs(ws)) }

    /// The tab in front among `all`, the workspace's tabs as `tabs(_:)` gives them.
    func selectedTab(_ ws: WorkspaceRef, in all: [WorkspaceTab]) -> WorkspaceTab? {
        if case .agent(let r) = destination, r.serverId == ws.serverId, all.contains(.agent(r.agentId)) { return .agent(r.agentId) }
        if let s = tabState[key(ws)]?.selected, all.contains(s) { return s }
        return all.first
    }

    /// The tab strip a workspace view draws.
    func makeTabStrip(_ ws: WorkspaceRef) -> WorkspaceTabStrip {
        let tabs = tabs(ws)
        return WorkspaceTabStrip(tabs: tabs, selected: selectedTab(ws, in: tabs))
    }

    /// What a workspace view draws its tabs from: the strip derived for it, or, before its task first derives
    /// one, the strip as it is now.
    func tabStrip(_ ws: WorkspaceRef) -> WorkspaceTabStrip { tabStrips[ws] ?? makeTabStrip(ws) }

    /// Keeps `tabStrips[ws]` current while a workspace view shows `ws`, deriving it once per change of the host's
    /// sessions, its terminals, the remembered tabs or the page in front. A session update that leaves the strip
    /// as it was redraws nothing. The last view to stop showing the workspace drops its strip.
    func followTabStrip(_ ws: WorkspaceRef) async {
        tabStripFollowers[ws, default: 0] += 1
        await followDerivation({ self.makeTabStrip(ws) }, refresh: navigationRefresh, cost: derivationCost) { strip in
            if self.tabStrips[ws] != strip { self.tabStrips[ws] = strip }
        }
        let remaining = (tabStripFollowers[ws] ?? 1) - 1
        if remaining > 0 {
            tabStripFollowers[ws] = remaining
        } else {
            tabStripFollowers[ws] = nil
            tabStrips[ws] = nil
        }
    }

    func select(_ tab: WorkspaceTab, in ws: WorkspaceRef) {
        select(tab, in: ws, recordOpen: true)
    }

    private func select(_ tab: WorkspaceTab, in ws: WorkspaceRef, recordOpen: Bool) {
        if recordOpen, case .agent(let id) = tab { markSessionOpen(AgentRef(serverId: ws.serverId, agentId: id)) }
        navigating {
            var state = tabState[key(ws)] ?? WorkspaceTabState()
            if case .agent(let id) = tab {
                if lastChat[ws] != id { lastChat[ws] = id }
            } else if let id = focusedChat(ws), lastChat[ws] != id {
                lastChat[ws] = id
            }
            if !state.order.contains(tab) { state.order = tabs(ws).filter { $0 != tab } + [tab] }
            state.selected = tab
            tabState[key(ws)] = state
            if case .agent(let id) = tab { destination = .agent(AgentRef(serverId: ws.serverId, agentId: id)) }
            else { destination = .workspace(ws) }
        }
    }

    /// Reorders within a group only; a session never moves among the documents or the reverse.
    func moveTab(from: Int, to: Int, in ws: WorkspaceRef) {
        var order = tabs(ws)
        guard order.indices.contains(from), order.indices.contains(to), from != to else { return }
        guard order[from].isDocument == order[to].isDocument else { return }
        let t = order.remove(at: from)
        order.insert(t, at: to)
        tabState[key(ws), default: WorkspaceTabState()].order = order
    }

    /// Drops a tab from the layout only; archiving agents and killing terminals is the caller's job.
    func removeTab(_ tab: WorkspaceTab, in ws: WorkspaceRef, replacement: WorkspaceTab? = nil) {
        if replacement == nil && isKarkhanaTab(tab, in: ws) {
            closeKarkhanaTabs([tab], in: ws)
            return
        }
        navigating { removeTabAndSelect(tab, in: ws, replacement: replacement) }
    }

    private func removeTabAndSelect(_ tab: WorkspaceTab, in ws: WorkspaceRef, replacement: WorkspaceTab?) {
        let all = tabs(ws)
        var state = tabState[key(ws)] ?? WorkspaceTabState()
        var order = all
        if let i = order.firstIndex(of: tab) {
            if let replacement {
                // 新会话一出现，tabs() 就把它自动补在末尾；草稿再换成它会出现两个同样的标签，先去掉补的那个。
                order.removeAll { $0 == replacement }
                order[order.firstIndex(of: tab) ?? i] = replacement
            } else { order.remove(at: i) }
        }
        state.order = order
        let wasSelected = selectedTab(ws) == tab
        tabState[key(ws)] = state
        if let replacement { select(replacement, in: ws) }
        else if wasSelected {
            let i = all.firstIndex(of: tab) ?? 0
            let next = order.indices.contains(i) ? order[i] : order.last
            if let next { select(next, in: ws) } else { state.selected = nil; tabState[key(ws)] = state; destination = .workspace(ws) }
        }
    }

    /// Closes every file and web page tab of the workspace. If the selection was a document, the last session
    /// tab takes over; a selected session stays selected.
    func closeDocuments(in ws: WorkspaceRef) {
        navigating { closeDocumentsAndSelect(in: ws) }
    }

    private func closeDocumentsAndSelect(in ws: WorkspaceRef) {
        let all = tabs(ws)
        let previous = selectedTab(ws)
        var state = tabState[key(ws)] ?? WorkspaceTabState()
        state.order = all.filter { !$0.closesWithDocuments }
        tabState[key(ws)] = state

        if let previous, !previous.isDocument { return }
        if let id = focusedChat(ws), state.order.contains(.agent(id)) {
            select(.agent(id), in: ws)
        } else if let next = state.order.last(where: { !$0.isDocument }) ?? state.order.first {
            select(next, in: ws)
        } else {
            state.selected = nil
            tabState[key(ws)] = state
            destination = .workspace(ws)
        }
    }

    private(set) var appActive = true
    /// A Mac scene stays active while its window sits behind another app, so notifications ask AppKit instead.
    private var isFrontmost: Bool {
        #if os(macOS)
        NSApp.isActive
        #else
        appActive
        #endif
    }

    private var started = false

    #if os(macOS)
    private var lastInputNotedAt = Date.distantPast

    /// 同一段操作 20 秒内只记一次，免得每次滚动都触发上报。
    private func noteUserInput() {
        let now = Date()
        guard now.timeIntervalSince(lastInputNotedAt) >= 20 else { return }
        lastInputNotedAt = now
        hosts.forEach { $0.noteActivity() }
    }

    /// AppDelegate 在 App 切到最前 / 退到别的 App 后面时调用。
    func setFrontmost(_ frontmost: Bool) {
        hosts.forEach { $0.setFrontmost(frontmost) }
    }
    #endif

    /// The main window's `.task` holds this for the window's life. Every main window shares one loop.
    func runRunningAgentRefresh() async {
        await runningAgentLoop.hold { [weak self] in await self?.refreshRunningAgentsUntilCancelled() }
    }

    /// The daemon pushes a running session only when its state changes, so its "last active" time is read again
    /// once a minute: one `fetch_agent_request` per running session per connected host.
    private func refreshRunningAgentsUntilCancelled() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            // iOS 后台状态由推送接管，不为不可见的活动时间刷新发起逐会话请求。
            #if os(iOS)
            guard appActive else { continue }
            #endif
            hosts.forEach { $0.refreshRunningAgents() }
        }
    }

    /// 只跑一次：iOS 上实时活动的推送令牌可能在后台把 App 唤醒，那时窗口还没出来就要先连上机器。
    func start() async {
        guard !started else {
            await loadSavedHosts()
            return
        }
        started = true
        #if DEBUG && PASEO_REPLAY
        if let replay = DebugStreamReplay.active { replay.play(); return }
        #endif
        NotificationManager.shared.setUp()
        NotificationManager.shared.onOpen = { [weak self] ref in self?.openSidebarLink(ref) }
        NotificationManager.shared.onOpenInbox = { [weak self] id in self?.openInboxNotification(id) }
        NotificationManager.shared.onAction = { [weak self] ref, action in await self?.handleNotification(action, ref: ref) }
        await loadSavedHosts()
        hosts.forEach {
            $0.setAppVisible(appActive)
            $0.start()
        }
        networkPathRecovery = NetworkPathRecovery { [weak self] in
            self?.hosts.forEach { $0.networkPathBecameUsable() }
        }
        hosts.filter { $0.label == Self.unnamedHost }.forEach { adoptHostname($0) }
        #if os(macOS)
        // 在窗口里点、敲键盘、滚动都算在用：坐在 Mac 前看会话时，daemon 不该把通知推到手机。
        _ = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] event in
            MainActor.assumeIsolated { self?.noteUserInput() }
            return event
        }
        #endif
        #if DEBUG
        // Development: PASEO_OPEN=<agent id prefix>[:subagents|:host[:files|changes|terminal|scripts]] opens a screen for screenshots.
        if let spec = ProcessInfo.processInfo.environment["PASEO_OPEN"], !spec.isEmpty {
            let parts = spec.split(separator: ":").map(String.init)
            let pages: [String: Destination] = ["newChat": .newChat, "projects": .projects, "history": .history,
                                                "schedules": .schedules, "usage": .usage]
            // unarchive:<会话完整 id>：测试「取消归档并恢复工作区」（已归档会话不在会话列表里，要写完整 id）
            if parts[0] == "unarchive", parts.count > 1 {
                Task {
                    for _ in 0..<600 {
                        if let h = hosts.first(where: { $0.state == .connected }) {
                            await unarchiveAndRestore(AgentRef(serverId: h.id, agentId: parts[1]), open: true)
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
                return
            }
            // home: the session list itself (iPhone's root), e.g. with PASEO_SWIPE_DEMO=1.
            if parts[0] == "home" { destination = nil; return }
            if let page = pages[parts[0]] {
                destination = page
                if parts.count > 1 { debugSheet = parts[1] }
                return
            }
            debugPane = parts.count > 1 ? parts[1] : nil
            debugHostTab = parts.count > 2 ? parts[2] : nil
            Task {
                for _ in 0..<100 {
                    if let (h, a) = hosts.lazy.compactMap({ h in h.agents.values.first { $0.id.hasPrefix(parts[0]) }.map { (h, $0) } }).first {
                        open(AgentRef(serverId: h.id, agentId: a.id))
                        // PASEO_THEN_OPEN=<prefix>[,<prefix>…]: then open each, 8 s apart (e.g. parent → subagent → parent).
                        for next in (ProcessInfo.processInfo.environment["PASEO_THEN_OPEN"] ?? "").split(separator: ",") {
                            try? await Task.sleep(for: .seconds(8))
                            if let b = h.agents.values.first(where: { $0.id.hasPrefix(next) }) { open(AgentRef(serverId: h.id, agentId: b.id)) }
                        }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        #endif
    }

    /// PASEO_DUMP_PROVIDERS: what the app holds as provider entries (provider, status, model ids), to debug model labels.
    func dumpProviders(to path: String) async {
        try? await Task.sleep(for: .seconds(15))
        var lines: [String] = []
        for h in hosts {
            lines.append("host \(h.label) state=\(h.state) entries=\(h.providers.count)")
            for e in h.providers {
                let ids: [String] = (e["models"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }
                let name: String = e["provider"]?.stringValue ?? "?"
                let status: String = e["status"]?.stringValue ?? "?"
                let keys: String = (e.objectValue?.keys.sorted() ?? []).joined(separator: ",")
                lines.append("  " + name + " status=" + status + " models=" + String(ids.count) + " " + ids.prefix(3).joined(separator: ",") + " keys=" + keys)
            }
        }
        try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        exit(0)
    }

    var debugPane: String?
    var debugSheet: String?
    var debugHostTab: String?

    /// An expanded workspace and one of its children can refer to the same chat.
    @ObservationIgnored private(set) var activatedRowID: String?
    var sidebarReveal: NavSidebarRow?
    private var pendingSidebarOpen: AgentRef?

    var orderedSessions: [AgentRef] { navSidebarRows.map(\.ref) }

    func activateSidebar(_ ref: AgentRef, id: String, child: Bool) {
        if sidebarTab == .karkhana || child { openSeatSession(ref) }
        else { openRow(ref) }
        activatedRowID = id
    }

    func activateSidebar(at index: Int) {
        let rows = navSidebarRows
        guard rows.indices.contains(index) else { return }
        let row = rows[index]
        activateSidebar(row.ref, id: row.id, child: row.isChild)
        sidebarReveal = row
        keyboard.sidebarRow = row
    }

    func step(_ delta: Int) {
        let rows = navSidebarRows
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == activatedRowID }
            ?? rows.firstIndex { destination == .agent($0.ref) }
            ?? rows.firstIndex { row in
                guard sidebarTab == .sessions, !row.isChild, let ws = currentWorkspace else { return false }
                return row.id == "row:" + key(ws)
            }
        activateSidebar(at: index.map { ($0 + delta + rows.count) % rows.count } ?? 0)
    }

    func revealSidebarRow(_ ref: AgentRef) {
        let rows = navSidebarRows
        let row = rows.first { $0.ref == ref && $0.isChild } ?? rows.first { $0.ref == ref }
        keyboard.sidebarRow = row
        activatedRowID = row?.id
        sidebarReveal = row
    }

    /// A launch link can precede both the host directory and workspace metadata.
    func openSidebarLink(_ ref: AgentRef) {
        openSeatSession(ref)
        pendingSidebarOpen = ref
        finishSidebarOpen()
    }

    var resolvedSidebarOpen: AgentRef? {
        guard let ref = pendingSidebarOpen, let host = host(ref.serverId), let agent = host.agent(ref.agentId) else { return nil }
        if let id = agent.workspaceId, host.workspaces[id] == nil,
           !isPreviousSeatChat(agent, on: host), !belongsToKarkhana(agent, on: host) { return nil }
        return ref
    }

    func finishSidebarOpen() {
        guard let ref = resolvedSidebarOpen, let host = host(ref.serverId), let agent = host.agent(ref.agentId) else { return }
        pendingSidebarOpen = nil
        guard eligible(agent, on: host) else { return }
        navigating {
            let karkhana = belongsToKarkhana(agent, on: host)
            sidebarTab = karkhana ? .karkhana : .sessions
            search = ""
            if sidebarTab == .sessions {
                if hostFilter != nil && hostFilter != host.id { hostFilter = nil }
                if !matchesLabels(agent, in: host) { labelFilter = [] }
                let project = "project:" + groupName(host.id, projectName(of: agent, in: host))
                if hiddenProjects.contains(project) { hiddenProjects.remove(project) }
                let key = Self.rowKey(serverId: host.id, agent: agent)
                if let id = agent.workspaceId, (sidebarSessionIndex()[host.id + "|" + id]?.count ?? 0) > 1,
                   !expandedSessionRows.contains(key) { expandedSessionRows.insert(key) }
                for group in groups where group.rows.contains(where: { $0.ref == ref }) { expandGroup(group.id) }
            }
        }
        revealSidebarRow(ref)
    }

    func host(_ serverId: String) -> HostStore? { hosts.first { $0.id == serverId } }

    /// One session, observed on its own: a view that reads it is not redrawn when another session changes.
    func agent(_ ref: AgentRef) -> Agent? { host(ref.serverId)?.agent(ref.agentId) }

    /// Parses a pairing link and adds (or updates) the machine. Throws on an invalid link.
    @discardableResult
    func addHost(link: String, label: String, password: String?) async throws -> HostStore {
        var offer = try PairingOffer.parse(link)
        if let password, !password.isEmpty { offer.password = password }
        await loadSavedHosts()
        if let existing = host(offer.serverId) {
            existing.label = label.isEmpty ? existing.label : label
            existing.updatePassword(offer.password)
            persist()
            return existing
        }
        let store = makeStore(offer, label: label.isEmpty ? Self.unnamedHost : label)
        hosts.append(store)
        persist()
        store.start()
        if label.isEmpty { adoptHostname(store) }
        return store
    }

    /// Placeholder until a machine added without a name reports its own.
    private static let unnamedHost = "新机器"

    /// Names a machine added without a name after its host name ("Johns-Mac-mini.local" → "Johns-Mac-mini")
    /// once it connects, unless the user renamed it meanwhile.
    private func adoptHostname(_ store: HostStore) {
        Task { [weak self] in
            for _ in 0..<120 {
                if let name = store.serverInfo?.hostname?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                    guard let self, self.host(store.id) === store, store.label == Self.unnamedHost else { return }
                    store.label = name.hasSuffix(".local") ? String(name.dropLast(6)) : name
                    self.persist(inBackground: true)
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Adds a daemon reached by address (no relay): connects once to learn its server id, then saves it.
    func addDirectHost(address: String, useTls: Bool, label: String, password: String?) async throws -> HostStore {
        await loadSavedHosts()
        var endpoint = address.trimmingCharacters(in: .whitespaces)
        for prefix in ["ws://", "wss://", "http://", "https://", "tcp://"] where endpoint.hasPrefix(prefix) { endpoint.removeFirst(prefix.count) }
        if let slash = endpoint.firstIndex(of: "/") { endpoint = String(endpoint[..<slash]) }
        if !endpoint.contains(":") || endpoint.hasSuffix("]") { endpoint += ":6767" }
        let pw = password.flatMap { $0.isEmpty ? nil : $0 }
        let probe = PairingOffer.direct(serverId: "", endpoint: endpoint, useTls: useTls, password: pw)
        let c = try await DaemonConnection.connectDirect(url: probe.directWebSocketURL(),
                                                         hello: HelloOptions(clientId: clientId, password: pw, appVersion: appVersion),
                                                         expectedServerId: "")
        let info = await c.serverInfo
        await c.close()
        guard let serverId = info?.serverId, !serverId.isEmpty else { throw HostStore.ActionError.rejected(String(localized: "没有拿到这台机器的 ID", bundle: AppBuild.resources)) }
        let offer = PairingOffer.direct(serverId: serverId, endpoint: endpoint, useTls: useTls, password: pw)
        if let existing = host(serverId) {
            // Already paired through the relay: keep that connection, just remember the name.
            existing.label = label.isEmpty ? existing.label : label
            persist()
            return existing
        }
        let store = makeStore(offer, label: label.isEmpty ? (info?.hostname ?? endpoint) : label)
        hosts.append(store)
        persist()
        store.start()
        return store
    }

    func removeHost(_ serverId: String) {
        guard savedHostsApplied else { return }
        host(serverId)?.stop()
        if inbox.rememberedHostId == serverId { AppDefaults.store.removeObject(forKey: Self.inboxHostKey) }
        inbox.forgetHost(serverId)
        AppDefaults.store.removeObject(forKey: "hostAutoConnectPaused." + serverId)
        AppDefaults.store.removeObject(forKey: "hostReconnectProgress." + serverId)
        hosts.removeAll { $0.id == serverId }
        if case .agent(let r) = destination, r.serverId == serverId { destination = nil }
        if hostFilter == serverId { hostFilter = nil }
        persist()
    }

    func rename(host serverId: String, to label: String) {
        host(serverId)?.label = label
        persist()
    }

    func setPassword(host serverId: String, _ password: String?) {
        host(serverId)?.updatePassword(password)
        persist()
    }

    func setAutomaticConnectionPaused(host: HostStore, _ paused: Bool) {
        host.setAutomaticConnectionPaused(paused)
        Self.persistReconnectState(serverId: host.id, paused: host.automaticConnectionPaused, progress: host.reconnectProgress)
    }

    private static func persistReconnectState(serverId: String, paused: Bool, progress: HostReconnectProgress?) {
        AppDefaults.store.set(paused, forKey: "hostAutoConnectPaused." + serverId)
        let key = "hostReconnectProgress." + serverId
        if let progress, let data = try? JSONEncoder().encode(progress) { AppDefaults.store.set(data, forKey: key) }
        else { AppDefaults.store.removeObject(forKey: key) }
    }

    func setAppVisible(_ visible: Bool) {
        if !visible { flushPendingWrites() }
        appActive = visible
        hosts.forEach { $0.setAppVisible(visible) }
    }

    /// 用户看得到 App（Mac 一直算；iOS 不是被通知按钮从后台唤醒的）：这时才直接打开会话。
    private static var userCanSee: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState != .background
        #else
        true
        #endif
    }

    /// Reply / allow / deny straight from a notification, without opening the session.
    /// Permission buttons only answer a single plain tool request; questions and plans need the session.
    /// iOS：按钮会把挂起的 App 从后台唤醒，那时和机器的连接早断了——先申请后台时间、重连、等会话和待批准请求
    /// 加载出来（最多 20 秒）再处理，做完才返回。
    func handleNotification(_ action: NotificationManager.NotificationAction, ref: AgentRef) async {
        #if os(iOS)
        let bg = UIApplication.shared.beginBackgroundTask(withName: "paseo.notification-action")
        defer { if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) } }
        #endif
        await start()
        guard let host = host(ref.serverId) else { return }
        let isReply: Bool = { if case .reply = action { return true } else { return false } }()
        for _ in 0..<40 {
            if host.state == .connected, let a = host.agents[ref.agentId], isReply || !a.pendingPermissions.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        let title = host.agents[ref.agentId]?.displayTitle ?? String(localized: "会话", bundle: AppBuild.resources)
        do {
            switch action {
            case .reply(let text):
                guard host.state == .connected else { throw HostStore.ActionError.notConnected }
                try await host.send(text, to: ref.agentId, steer: true)
            case .allow, .deny:
                guard host.state == .connected else { throw HostStore.ActionError.notConnected }
                let pending = host.agents[ref.agentId]?.pendingPermissions ?? []
                let requestId: String? = { switch action { case .allow(let id), .deny(let id): id; default: nil } }()
                // 只处理通知对应的那个请求；通知没带 id（同时有多个请求）或那个请求已处理过，就不替用户批别的。
                let target = requestId.flatMap { id in pending.first { $0.id == id } }
                guard let request = target, request.kind != "question", request.kind != "plan" else {
                    if requestId != nil, target == nil {
                        NotificationManager.shared.postFailure(String(localized: "已经处理过了 · \(title)", bundle: AppBuild.resources), body: String(localized: "通知里的这个请求已经不在等你批准了。", bundle: AppBuild.resources), ref: ref)
                    } else if Self.userCanSee {
                        open(ref)
                    } else {
                        NotificationManager.shared.postFailure(String(localized: "要在 App 里处理 · \(title)", bundle: AppBuild.resources), body: String(localized: "这是问题、计划或多个请求，点这里打开会话。", bundle: AppBuild.resources), ref: ref)
                    }
                    return
                }
                let allow: Bool = { if case .allow = action { return true } else { return false } }()
                var response: [String: JSONValue] = ["behavior": .string(allow ? "allow" : "deny")]
                if let a = request.actions.first(where: { ($0.behavior == "deny") != allow }) {
                    response["behavior"] = .string(a.behavior)
                    response["selectedActionId"] = .string(a.id)
                }
                if !allow { response["message"] = "Denied by user" }
                try await host.respond(to: request, agentId: ref.agentId, response: response)
            }
        } catch {
            NotificationManager.shared.postFailure(String(localized: "没能完成 · \(title)", bundle: AppBuild.resources), body: "\(error)", ref: ref)
        }
    }

    /// Hears of each session the host adds, so worker sessions are named without a scan of every session.
    private func followSessions(of store: HostStore) {
        store.onSessionArrived = { [weak self] agent in self?.noteSessionArrived(agent) }
    }

    private func makeStore(_ offer: PairingOffer, label: String) -> HostStore {
        let progress = AppDefaults.store.data(forKey: "hostReconnectProgress." + offer.serverId)
            .flatMap { try? JSONDecoder().decode(HostReconnectProgress.self, from: $0) }
        let store = HostStore(offer: offer, label: label, clientId: clientId, appVersion: appVersion,
                              automaticConnectionPaused: AppDefaults.store.bool(forKey: "hostAutoConnectPaused." + offer.serverId),
                              reconnectProgress: progress)
        store.onReconnectStateChange = { paused, progress in
            Self.persistReconnectState(serverId: offer.serverId, paused: paused, progress: progress)
        }
        #if os(macOS)
        store.setFrontmost(NSApp?.isActive ?? true)
        #endif
        followSessions(of: store)
        store.onConnected = { [weak self] in self?.derivationCost.noteConnected() }
        store.onAttention = { [weak self, weak store] e in
            Task { [weak self, weak store] in
                guard let self, let store else { return }
                guard LocalAttentionPolicy.shouldPost(e, isViewing: {
                    self.isFrontmost && self.destination == .agent(AgentRef(serverId: e.serverId, agentId: e.agentId))
                }), self.hosts.contains(where: { $0 === store }) else { return }
                // 需要批准且只有一个请求时，把它的 id 带进通知，按钮只处理这一个。
                let pending = store.agents[e.agentId]?.pendingPermissions ?? []
                let requestId = e.reason == "permission" && pending.count == 1 ? pending.first?.id : nil
                let agent = store.agents[e.agentId]
                let agentTitle = agent?.displayTitle ?? String(localized: "会话", bundle: AppBuild.resources)
                let workspace = agent?.workspaceId.flatMap { store.workspaces[$0] }
                let workspaceTitle = workspace?.title.flatMap { $0.isEmpty ? nil : $0 } ?? agentTitle
                NotificationManager.shared.post(e, hostLabel: store.label, workspaceTitle: workspaceTitle, agentTitle: agentTitle,
                                                requestId: requestId)
            }
        }
        return store
    }

    private func persist(inBackground: Bool = false) {
        // An empty list is writable only after the original list has been applied.
        guard savedHostsApplied else { return }
        #if DEBUG && PASEO_REPLAY
        // 回放设置中的操作也不得写入日常连接所在的钥匙串。
        guard DebugStreamReplay.active == nil else { return }
        #endif
        let stored = hosts.map { StoredHost(label: $0.label, offer: $0.offer) }
        let account = Self.hostsKey
        let save: @Sendable () -> Void = {
            if let data = try? JSONEncoder().encode(stored) { Keychain.save(data, account: account) }
        }
        // Preserve write order if a settings edit follows a startup seed or automatic rename.
        if inBackground {
            Self.hostKeychainQueue.async(execute: save)
        } else {
            Self.hostKeychainQueue.sync(execute: save)
        }
    }
}

extension HostStore {
    /// A workspace's status mark, from its sessions' latest turns. The daemon's own workspace status counts
    /// background work as running; it stands in only when no session of the workspace is loaded.
    func statusBucket(of workspace: Workspace) -> StatusBucket {
        let sessions = agents.values.filter { $0.workspaceId == workspace.id && $0.archivedAt == nil && !$0.isSubagent }
        if let most = sessions.map(\.bucket).min() { return most }
        return workspace.status == .running ? .done : workspace.status
    }
}
