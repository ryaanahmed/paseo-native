// Agent tab: timeline, inline permission cards at the live head, composer.
// Official: panels/agent-panel.tsx, agent-stream/view.tsx.

import PaseoKit
import SwiftUI

struct AgentView: View {
    let host: HostStore
    let agentId: String
    let workspace: Workspace?
    var messageNavigation: (@MainActor (AgentRef) -> Void)?
    @AppStorage("timelineDetail", store: AppDefaults.store) private var timelineDetail = TimelineDetail.collapseTurns.rawValue
    @AppStorage("autoExpandReasoning", store: AppDefaults.store) private var autoExpandReasoning = true
    private var collapseTurns: Bool { timelineDetail == TimelineDetail.collapseTurns.rawValue }
    private static let bottomID = TimelineScroller<EmptyView>.bottomID
    @State private var toolDetailID: String?
    @State private var lightboxGallery: LightboxGallery
    @State private var atBottom = true
    /// 聊天区可视高度（去掉工具栏等安全区）：内容至少撑满它，见下面 frame(minHeight:)
    @State private var viewportHeight: CGFloat = 0
    @State private var finding = false
    @State private var findQuery = ""
    @State private var matchIndex = 0
    @State private var showOutline = false
    @State private var loadingAll = false
    @State private var history: AgentTimeline?
    @State private var historyCache = TimelineHistoryCache()
    @State private var historyTask: Task<Void, Never>?
    @State private var matches: [String] = []
    @State private var reading: TimelineReadingState
    @State private var viewport = TimelineViewport()
    /// A row the scroller is bringing to a distance from the top; follow waits while it is set.
    @State private var pendingHold: TimelineHold?
    /// Where the scroller starts; the scroller owns the position after that.
    private let initialScrollPosition: ScrollPosition
    /// A saved position in the live timeline, restored once the session has opened at latest.
    @State private var restoreAnchor: TimelineReadingAnchor?
    /// Waits for the opened list to have rows, then restores `restoreAnchor`; cancelled when the view goes.
    @State private var restoreTask: Task<Void, Never>?
    /// Counts jumps to the bottom (open, send, the chip, back to latest); each is one scroll.
    @State private var bottomJumps = 0
    @State private var bottomRequests = ScrollToBottomRequests()
    /// Scrolls asked for from the keyboard; made once, so the scroller observes one object.
    @State private var keyScrolls = TimelineKeyScrolls()
    @State private var displayCache: DisplayItemCache
    /// The history window's display items. Apart from the live cache, so opening the history window
    /// and returning from it rebuild neither: the live cache stays valid for the live timeline and
    /// takes in what arrived meanwhile from its last revision. The window holds at most 81 rows.
    @State private var historyDisplay = DisplayItemCache()
    /// One older page at a time.
    @State private var loadingOlder = false

    init(host: HostStore, agentId: String, workspace: Workspace?, reading: TimelineReadingState = TimelineReadingState(), displayCache: DisplayItemCache = DisplayItemCache(), lightboxGallery: LightboxGallery = LightboxGallery(), messageNavigation: (@MainActor (AgentRef) -> Void)? = nil) {
        self.host = host; self.agentId = agentId; self.workspace = workspace
        _lightboxGallery = State(initialValue: lightboxGallery)
        _links = State(initialValue: SessionLinks(host: host, agentId: agentId, workspace: workspace))
        self.messageNavigation = messageNavigation
        _reading = State(initialValue: reading)
        _displayCache = State(initialValue: displayCache)
        let restore = reading.shouldRestorePosition(
            enabled: reading.restoreOnNextAppearance || AppDefaults.store.bool(forKey: "restoreSessionReadingPosition"),
            liveFirstRowID: host.timelines[agentId]?.rows.first?.id)
        // A saved position restores by its anchor row; one saved without a row opens at latest.
        let anchor = restore ? reading.anchor : nil
        _atBottom = State(initialValue: anchor == nil)
        if let anchor, reading.historyWindow != nil {
            initialScrollPosition = ScrollPosition(idType: String.self)
            _pendingHold = State(initialValue: TimelineHold(anchor: anchor, reason: .restore))
        } else {
            // A live position restores the way a far jump lands: the session opens at latest, then
            // the window is replaced around the anchor. An id scroll on a freshly mounted stack
            // lands several items from its target, and asking again lands in the same place.
            initialScrollPosition = ScrollPosition(idType: String.self, edge: .bottom)
            _restoreAnchor = State(initialValue: anchor)
        }
    }

    /// Brings a saved anchor back into the opened session, as `showMessage` does for a jump. An
    /// anchor no longer among the display items leaves the session at latest.
    private func restore(_ anchor: TimelineReadingAnchor) {
        guard reading.historyWindow == nil else { return }
        liveItems()
        guard let index = displayCache.index(of: anchor.id) else { return }
        let list = displayCache.list()
        if !reading.window.range(in: list).contains(index) {
            reading.window = .around(index, in: list)
            viewport.reset()
        }
        atBottom = false
        pendingHold = TimelineHold(anchor: anchor, reason: .restore)
    }

    /// A display item's index on the route on screen, for the viewport to estimate where a landing's
    /// target lies.
    private func itemIndexOnScreen() -> @MainActor (String) -> Int? {
        let reading = reading, live = displayCache, history = historyDisplay
        return { id in reading.historyWindow == nil ? live.index(of: id) : history.index(of: id) }
    }

    /// The history window's display items, up to date after this call.
    @discardableResult private func historyItems(_ window: AgentTimeline) -> [DisplayItem] {
        historyDisplay.items(window, lastTurnActive: agent?.status == .running,
                             collapse: false, separateReasoning: autoExpandReasoning)
    }

    /// The cache that built the items on screen, for what it derives beside the items. Rows read
    /// `displayCache.renders` on both routes: the ids are the same rows.
    private var shownDisplay: DisplayItemCache { reading.historyWindow == nil ? displayCache : historyDisplay }

    /// The live timeline's display items, as the live route draws them. Up to date after this call,
    /// so `displayCache.list()` and `index(of:)` resolve against them.
    @discardableResult private func liveItems() -> [DisplayItem] {
        displayCache.items(timeline, lastTurnActive: agent?.status == .running,
                           collapse: collapseTurns, separateReasoning: autoExpandReasoning)
    }

    /// What `items` draw, as the stall record and the render cache read it: the expansion choices and
    /// the two settings that open tool groups by default.
    private func toolPreviews(_ items: [DisplayItem]) -> ToolPreviewWindow {
        ToolPreviewWindow(items: items, expanded: reading.expanded,
                          fullDetail: timelineDetail == TimelineDetail.full.rawValue,
                          autoExpandReasoning: autoExpandReasoning)
    }

    /// Prepares the rows `next` mounts off the main actor, then replaces the mounted window under
    /// the reader and holds the row they read where it was, so the rows it adds parse and measure
    /// nothing as they are drawn. Cancelled with the rest check that asked for it, before anything
    /// changes. A window extends only where a scroll came to rest near its edge, away from the
    /// newest item, so follow is off after it: left on, the follow check that runs when the hold
    /// ends scrolled the list to the bottom.
    private func changeWindow(to next: TimelineWindow) async {
        let from = reading.window
        await displayCache.renders.prepare(toolPreviews(displayCache.items(addedBy: next, to: from)).rowsDrawn(),
                                           streaming: streamingRowID(of: timeline), whole: true)
        guard !Task.isCancelled, reading.historyWindow == nil, reading.window == from, pendingHold == nil else { return }
        let anchor = viewport.anchor
        if atBottom { atBottom = false }
        reading.window = next
        if let anchor { pendingHold = TimelineHold(anchor: anchor, reason: .windowChange) }
    }

    /// 60 more items above the mounted window. Within a page of the first loaded item, the daemon
    /// is also asked for the page before it.
    private func extendEarlier() async {
        guard reading.historyWindow == nil, pendingHold == nil else { return }
        liveItems()
        if let next = reading.window.extendedEarlier(in: displayCache.list()) { await changeWindow(to: next) }
        guard !Task.isCancelled else { return }
        liveItems()
        if reading.window.range(in: displayCache.list()).lowerBound < TimelineWindow.page { loadOlderPage() }
    }

    /// 60 more items below the mounted window; it attaches when it reaches the newest item.
    private func extendLater() async {
        guard reading.historyWindow == nil, pendingHold == nil else { return }
        liveItems()
        guard let next = reading.window.extendedLater(in: displayCache.list()) else { return }
        await changeWindow(to: next)
    }

    /// One older page at a time. It lands above the mounted window, which is keyed by its first
    /// item. Recheck the edge after the page advances the cursor.
    private func loadOlderPage() {
        guard !loadingOlder, let timeline, timeline.hasOlder else { return }
        let cursor = timeline.startCursor
        loadingOlder = true
        Task {
            await host.loadOlder(agentId)
            StallRecorder.shared.count(.olderPage)
            loadingOlder = false
            if self.timeline?.startCursor != cursor { await edgeCheck() }
        }
    }

    /// A scroll came to rest: within `edgeMargin` items of the mounted window's top or bottom, the
    /// window extends on that side. By item count, not offset, so the stack's height estimates do not
    /// enter it; it walks at most the mounted items.
    private func edgeCheck() async {
        guard reading.historyWindow == nil, pendingHold == nil else { return }
        liveItems()
        let mounted = displayCache.mounted(reading.window)
        guard !mounted.isEmpty else { return }
        if let top = viewport.anchor?.id, let index = mounted.firstIndex(where: { $0.id == top }),
           index < TimelineWindow.edgeMargin {
            await extendEarlier()
        } else if let bottom = viewport.lastVisible, let index = mounted.lastIndex(where: { $0.id == bottom }),
                  index >= mounted.count - TimelineWindow.edgeMargin {
            await extendLater()
        }
    }

    /// An edge button's extension, in the rest check's place: a scroll that starts cancels it, as
    /// does the view going.
    private func extendFromButton(earlier: Bool) {
        viewport.restCheck?.cancel()
        viewport.restCheck = Task {
            if earlier { await extendEarlier() } else { await extendLater() }
        }
    }

    /// Runs the edge check 64 ms after a scroll the person made comes to rest, by the wheel or a key;
    /// a new scroll cancels it.
    private func scheduleEdgeCheck() {
        viewport.restCheck?.cancel()
        viewport.restCheck = Task {
            do { try await Task.sleep(for: .milliseconds(64)) } catch { return }
            await edgeCheck()
        }
    }

    @Environment(AppModel.self) private var model
    @State private var actionError: String?

    private var agent: Agent? { host.agents[agentId] }
    private var timeline: AgentTimeline? { host.timelines[agentId] }


    private var lastUserMessageId: String? {
        timeline?.rows.last { if case .userMessage = $0.item { true } else { false } }?.id
    }

    // MARK: Find & outline

    /// What find and the history window's edges read. They read it in their own views, so a finished
    /// join redraws them and not this one.
    private var searchSource: SearchSource {
        SearchSource(joins: historyCache, hasHistory: history != nil, host: host, agentId: agentId)
    }

    /// Find, the outline and the history window read the joined history while they show.
    private var readsJoinedHistory: Bool { finding || showOutline || reading.historyWindow != nil }
    private var displayedTimeline: AgentTimeline? { reading.historyWindow ?? timeline }

    /// The row whose reply may still be streaming, which preparation leaves to its view: the newest row
    /// of `shown` while the agent runs.
    private func streamingRowID(of shown: AgentTimeline?) -> String? {
        agent?.status == .running ? shown?.rows.last?.id : nil
    }

    private var currentMatch: String? {
        guard finding, !matches.isEmpty else { return nil }
        return matches[min(matchIndex, matches.count - 1)]
    }

    private func step(_ d: Int) {
        guard !matches.isEmpty else { return }
        matchIndex = (min(matchIndex, matches.count - 1) + d + matches.count) % matches.count
        jump()
    }

    private func jump() {
        guard let id = currentMatch else { return }
        showMessage(id)
    }

    private var outline: some View {
        SessionOutline(history: historyCache, loading: loadingAll) { id in
            showOutline = false
            showMessage(id)
        }
    }

    /// Find and the outline work on the whole history.
    private func ensureFullHistory(reopening: Bool = false) {
        guard timeline?.hasOlder == true, !loadingAll else { return }
        let open = reopening ? SessionOpenPhases.requestFullHistory(host: host.id, agent: agentId) : nil
        loadingAll = true
        historyTask?.cancel()
        historyTask = Task {
            defer { loadingAll = false }
            do {
                let snapshot = try await host.fetchTimelineHistory(agentId, open: open)
                guard !Task.isCancelled else { return }
                history = snapshot
                if let open { SessionOpenPhases.published(open, revision: displayedTimeline?.revision ?? 0) }
            } catch {
                if !Task.isCancelled { actionError = String(localized: "加载历史失败：\(error)", bundle: AppBuild.resources) }
            }
        }
    }

    private func showMessage(_ id: String, snapshot: AgentTimeline? = nil, preferLatest: Bool = false) {
        let found: (source: AgentTimeline, window: AgentTimeline)? = if let snapshot {
            snapshot.window(around: id).map { (source: snapshot, window: $0) }
        } else {
            historyCache.window(around: id, history: history, live: timeline)
        }
        guard let found else { return }
        let source = found.source, window = found.window
        if preferLatest, window.rows.last?.id == source.rows.last?.id {
            returnToLatest()
            return
        }
        // Once paging reaches the live tail, keep receiving updates instead of leaving
        // a frozen history window with a permanently visible "load more" button.
        // Preserve the history view for targets hidden inside a collapsed live turn.
        liveItems()
        let liveItem = displayCache.itemID(drawing: id)
        let target = liveItem.flatMap { displayCache.index(of: $0) }
        let useLiveTimeline = target != nil && (!preferLatest || window.rows.last?.id == source.rows.last?.id)
        var item = liveItem ?? id
        if useLiveTimeline, let target {
            reading.historyWindow = nil
            // A target outside the mounted window replaces the window instead of scrolling to it: no
            // scroll then crosses more items than the window holds.
            let list = displayCache.list()
            if !reading.window.range(in: list).contains(target) {
                reading.window = .around(target, in: list)
                viewport.reset()
            }
        } else {
            reading.historyWindow = window
            _ = historyDisplay.items(window, lastTurnActive: agent?.status == .running,
                                 collapse: false, separateReasoning: autoExpandReasoning)
            item = historyDisplay.itemID(drawing: id) ?? id
        }
        atBottom = false
        pendingHold = TimelineHold(anchor: TimelineReadingAnchor(id: item, top: TimelineLanding.inset), reason: .jump)
    }

    /// Back to the newest message and following it: the last 120 items are mounted and the follow
    /// modifier scrolls once, without animation, and corrects a bounded number of times.
    private func returnToLatest() {
        let fromHistory = reading.historyWindow != nil
        reading.historyWindow = nil
        liveItems()
        let list = displayCache.list()
        let tail = TimelineWindow.tail(in: list)
        if fromHistory || !tail.range(in: list).overlaps(displayCache.mountedRange) { viewport.reset() }
        reading.window = tail
        atBottom = true
        pendingHold = nil
        bottomJumps += 1
    }

    /// Follow holds only while nothing else positions the timeline.
    private var followEnabled: Bool {
        reading.historyWindow == nil && reading.window.attached && pendingHold == nil
    }

    /// Built once per session view so the environment values below keep their identity.
    @State private var env: TimelineEnvironment?
    @State private var showConnecting = false
    /// 会话还活着、所在工作区却已被归档（官方客户端和其他设备上看不到它）时，记下可恢复的工作区 id。
    @State private var recoverableWorkspace: String?
    @State private var restoringWorkspace = false
    /// Made once, so the environment's link actions keep their identity between passes.
    @State private var links: SessionLinks

    private func makeEnvironment() -> TimelineEnvironment {
        let host = host, agentId = agentId, model = model
        let errorSink = { (e: String) in NotificationCenter.default.post(name: .timelineActionError, object: (agentId, e)) }
        let actions = TimelineActions(rewindModes: { host.agents[agentId]?.rewindModes ?? [] }, rewind: { messageId, mode in
            let text = host.timelines[agentId]?.rows.first { $0.id == messageId }.flatMap { if case .userMessage(let t, _) = $0.item { t } else { nil } }
            Task {
                do {
                    try await host.rewind(agentId, messageId: messageId, mode: mode)
                    if mode != "files", let text { NotificationCenter.default.post(name: .restoreComposer, object: text) }
                } catch { errorSink("\(error)") }
            }
        }, fork: { messageId, newWorkspace in
            Task {
                do {
                    let attachment = try await host.forkContext(agentId, boundaryMessageId: messageId)
                    model.startFork(from: AgentRef(serverId: host.id, agentId: agentId), attachment: attachment, newWorkspace: newWorkspace)
                } catch { errorSink(String(localized: "分叉失败：\(error)", bundle: AppBuild.resources)) }
            }
        })
        let cwd = agent?.cwd ?? workspace?.directory ?? "/"
        let reader = HostFileReader(cacheScope: host.id + "|" + cwd, messageImages: { try await host.messageImages($0) }) { raw in
            let path = (raw.hasPrefix("/") ? raw : cwd + "/" + raw)
            let dir = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
            return try? await host.readFile(cwd: dir, path: name, maxBytes: 20 * 1024 * 1024).data
        }
        let titles = AgentTitleLookup { id in host.agents[id]?.displayTitle ?? host.agents.first { $0.key.hasPrefix(id) }?.value.displayTitle }
        return TimelineEnvironment(actions: actions, fileReader: reader, agentTitle: titles, messageSender: MessageSenderLookup(host: host, model: model, navigate: messageNavigation))
    }

    /// Reconnecting / offline notice above the composer: a small glass capsule over the chat column.
    /// "Connecting" waits a moment first, so a normal launch (connected within a second or two) never flashes it.
    @ViewBuilder private var connectionBanner: some View {
        Group {
            switch host.state {
            case .connected, .idle: EmptyView()
            case .connecting:
                if showConnecting { notice { ProgressView().controlSize(.mini); Text("正在连接 \(host.label)…") } }
            case .waiting(let message, let retryAt):
                notice {
                    Image(systemName: "wifi.exclamationmark").foregroundStyle(Theme.dotWarning)
                    // 整句翻译（中英文语序不同）：倒计时作为插值嵌进同一句
                    Text("与 \(host.label) 的连接断开，\(Text(retryAt, style: .relative))后重试")
                    Button("立即重连") { host.reconnectNow() }.buttonStyle(.borderless).controlSize(.small)
                }
                .help(message)
            case .offline(let message, _):
                notice {
                    Image(systemName: "wifi.slash").foregroundStyle(Theme.dotWarning)
                    Text("\(host.label) 已离线，将在后台自动检查")
                    Button("立即重连") { host.reconnectNow() }.buttonStyle(.borderless).controlSize(.small)
                }
                .help(message)
            case .paused:
                notice {
                    Image(systemName: "pause.circle").foregroundStyle(Theme.muted)
                    Text("已暂停连接 \(host.label)")
                    Button("恢复自动连接") { model.setAutomaticConnectionPaused(host: host, false) }
                        .buttonStyle(.borderless).controlSize(.small)
                }
            case .failed(let message, _):
                notice {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.dotWarning)
                    Text("无法连接 \(host.label)：\(message)").lineLimit(2)
                }
            }
        }
        .task(id: isConnecting) {
            showConnecting = false
            guard isConnecting else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { showConnecting = true }
        }
    }

    private var isConnecting: Bool { if case .connecting = host.state { true } else { false } }

    /// 工作区被归档但会话还在跑（比如归档时会话正在回复，又被 daemon 唤醒）：官方客户端按工作区列会话，会看不到它。
    @ViewBuilder private var archivedWorkspaceBanner: some View {
        Group {
            if let ws = recoverableWorkspace {
                notice {
                    Image(systemName: "archivebox").foregroundStyle(Theme.dotWarning)
                    Text("这个会话所在的工作区已被归档，官方客户端和其他设备上看不到它").lineLimit(2)
                    Button("恢复工作区") {
                        restoringWorkspace = true
                        Task {
                            if (try? await host.restoreWorkspace(ws)) != nil { recoverableWorkspace = nil }   // 失败就留着提示条，可以再点
                            restoringWorkspace = false
                        }
                    }
                    .buttonStyle(.borderless).controlSize(.small).disabled(restoringWorkspace)
                }
            }
        }
        // 本地只加载了最近的非后台工作区，找不到不代表已归档：找不到时再问 daemon 这个工作区能不能恢复
        .task(id: "\(agent?.workspaceId ?? "")|\(host.workspaces.count)|\(agent?.archivedAt == nil)|\(host.state == .connected)") {
            recoverableWorkspace = nil
            guard host.state == .connected, let a = agent, a.archivedAt == nil, a.parentAgentId == nil,
                  let ws = a.workspaceId, host.workspaces[ws] == nil, !host.workspaces.isEmpty else { return }
            guard let state = try? await host.inspectWorkspaceRecovery(ws), state["kind"]?.stringValue == "recoverable" else { return }
            if host.workspaces[ws] == nil { recoverableWorkspace = ws }
        }
    }

    private func notice<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) { content() }
            .font(.ui(size: 12))
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 14).padding(.vertical, 6)
            .compatibleGlassEffect(in: Capsule())
            .frame(maxWidth: Theme.chatMaxWidth)
            .padding(.horizontal, 16).padding(.bottom, 4)
            .frame(maxWidth: .infinity)
            .transition(.opacity)
    }

    private func parentBanner(_ parentId: String) -> some View {
        // 跨机器开的子会话：父会话在 label `paseo.parent-server-id` 指的那台主机上。
        let parentHost = agent?.parentServerId.flatMap { model.host($0) } ?? host
        let parent = parentHost.agents[parentId]
        return HStack(spacing: 8) {
            Image(systemName: "arrow.turn.left.up").foregroundStyle(Theme.muted)
            Text("「\(parent?.displayTitle ?? String(parentId.prefix(7)))」的子会话").foregroundStyle(Theme.muted).lineLimit(1)
            Spacer()
            if parent != nil {
                Button("返回父会话") { model.open(AgentRef(serverId: parentHost.id, agentId: parentId)) }.buttonStyle(.bordered).controlSize(.small)
            }
        }
        .font(.ui(size: 12))
        .padding(10)
        .background(Theme.surface1, in: RoundedRectangle(cornerRadius: 10))
    }

    var body: some View {
        #if DEBUG
        let _ = TimelineScrollMetrics.active?.count("sessionBody")
        #endif
        let live = reading.historyWindow == nil
        let openDisplay: SessionOpenPhases.Display? = if let shown = displayedTimeline, shown.isLoaded {
            SessionOpenPhases.display(host: host.id, agent: agentId, revision: shown.revision)
        } else {
            nil
        }
        // The live route mounts the window's slice; the frozen history window is bounded already. The
        // body keeps only the count of all the items: a closure that held the array past this pass
        // would make the cache's next update copy every item.
        let itemCount: Int
        let items: [DisplayItem]
        if let window = reading.historyWindow {
            items = historyItems(window)
            itemCount = items.count
        } else {
            itemCount = liveItems().count
            items = displayCache.mounted(reading.window)
        }
        if let openDisplay { SessionOpenPhases.displayed(openDisplay) }
        let mountedRange = live ? displayCache.mountedRange : items.indices
        // The mounted items go to the recorder as they are; it counts their tool previews only if it
        // writes a stall line. Reading the expansion choices makes this body run again on a toggle.
        StallRecorder.shared.noteTimeline(session: agentId, displayItems: itemCount,
                                         mountedRange: mountedRange, followingBottom: atBottom,
                                         tools: toolPreviews(items))
        let attached = live && reading.window.attached
        let reader = env?.fileReader
        let detail = TimelineDetail(rawValue: timelineDetail) ?? .collapseTurns
        let galleryInputs = GalleryInputs(detail: detail, scope: reader?.cacheScope)
        let scrollRequests = TimelineScrollRequests(
            following: $atBottom, followEnabled: followEnabled, bottomJumps: bottomJumps,
            revision: displayedTimeline?.revision, latestID: items.last?.id, pendingHold: $pendingHold, keyScrolls: keyScrolls,
            keyScrolled: scheduleEdgeCheck)
        return VStack(spacing: 0) {
            TimelineScroller(initialPosition: initialScrollPosition, requests: scrollRequests, viewport: viewport,
                             mountedRange: mountedRange) {
                LazyVStack(alignment: .leading, spacing: 14) {
                    // The scroll target layout must start at (0, 0) and span the full width: SwiftUI resolves scroll
                    // targets from its left / bottom edge, so an outer padding of 16 showed up as a sideways offset of 16
                    // (column hugging the left edge) and a bottom 16 short. The reading column is applied per row instead,
                    // and these 2pt spacers plus the 14pt row spacing give the 16pt top and bottom margins.
                    Color.clear.frame(height: 2)
                    Group {
                    if let parentId = agent?.parentAgentId { parentBanner(parentId) }
                    if let e = host.timelines.loadError(agentId) {
                        HStack {
                            Banner(level: "error", message: e)
                            Button("重试") { host.retryTimeline(agentId) }.buttonStyle(.bordered)
                        }
                    }
                    if timeline?.isLoaded == true, timeline?.rows.isEmpty == true, agent?.status != .running {
                        ContentUnavailableView("还没有消息", systemImage: "bubble.left", description: Text("在下面输入要做的事"))
                            .frame(maxWidth: .infinity).padding(.top, 60)
                    }
                    if live, mountedRange.lowerBound > 0 || timeline?.hasOlder == true {
                        if loadingOlder && mountedRange.lowerBound == 0 { ProgressView().frame(maxWidth: .infinity) }
                        else { Button("加载更早") { extendFromButton(earlier: true) }.frame(maxWidth: .infinity) }
                    }
                    if let window = reading.historyWindow {
                        HistoryWindowTop(source: searchSource, window: window, show: { showMessage($0) },
                                         returnToLatest: returnToLatest)
                    }
                    ForEach(items) { item in
                        TimelineItemView(item: item)
                            .modifier(LayoutProbe(label: "item " + item.id))
                            .padding(4)
                            .background(item.id == currentMatch ? Theme.dotWarning.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 8))
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView(axis: .vertical)) } action: {
                                viewport.record($0, for: item.id)
                            }
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(LightboxGallery.coordinateSpace)).minY } action: {
                                viewport.recordDocumentTop($0, for: item.id)
                            }
                            .onAppear { viewport.reappear(item.id) }
                            .onDisappear { viewport.forget(item.id) }
                    }
                    .environment(\.timelineReadingState, reading)
                    .environment(\.sentImages, host.sentImages)
                    .environment(\.messageImagesConnected, host.state == .connected)
                    .environment(\.timelineActions, env?.actions ?? TimelineActions())
                    .environment(\.hostFileReader, env?.fileReader)
                    .environment(\.findQuery, finding ? findQuery : "")
                    .environment(\.agentTitle, env?.agentTitle)
                    .environment(\.messageSender, env?.messageSender)
                    .environment(\.foldedCompletions, shownDisplay.foldedCompletions)
                    .environment(\.peerServers, shownDisplay.peerServers)
                    .environment(\.timelineRenderCache, displayCache.renders)
                    if let window = reading.historyWindow {
                        HistoryWindowBottom(source: searchSource, window: window, show: { showMessage($0, preferLatest: true) })
                    }
                    // A window stopped short of the newest item: new output is not mounted until the
                    // reader asks for it or returns to latest.
                    if live, !attached {
                        HStack {
                            if mountedRange.upperBound < itemCount { Button("加载更多") { extendFromButton(earlier: false) } }
                            Spacer()
                            Button("返回最新消息") { returnToLatest() }
                        }
                    }
                    if attached, let agent {
                        ForEach(agent.pendingPermissions) { PermissionCard(host: host, agentId: agentId, request: $0) }
                        TurnFooter(agent: agent)
                    }
                    }
                    .modifier(ReadingColumn())
                    Color.clear.frame(height: 2).id(Self.bottomID)
                }
                // 内容不满一屏时撑满可视区、贴底：上方空白归内容所有。否则那块是滚动区里没有内容的空白，
                // macOS 26 上鼠标悬停在那里（或工具栏）时整块变亮（用户报告「新会话上面一截悬停变色」）
                .frame(minHeight: viewportHeight, alignment: .bottom)
                #if os(iOS)
                // Handle empty space behind the rows without taking taps from their
                // links, image previews, permission controls or selectable text.
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { PhoneKeyboard.dismiss() }
                }
                #endif
                .scrollTargetLayout()
                .modifier(LayoutProbe(label: "column"))
                // 会话图集：内容坐标系（滚动时不变），点开任意一张图可在整个会话的图片之间左右切换。
                .coordinateSpace(.named(LightboxGallery.coordinateSpace))
                .environment(\.lightboxGallery, lightboxGallery)
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            // Newer systems soften the top edge and hide the bottom effect; iOS 18 uses standard edges.
            .compatibleScrollEdgeEffects()
            .linkActions(links.actions)
            .onChange(of: workspace) { _, workspace in links.workspace = workspace }
            .overlay(alignment: .top) {
                if finding {
                    FindBar(source: searchSource, query: $findQuery, finding: $finding, matches: $matches,
                            matchIndex: $matchIndex, loading: loadingAll, step: step, jump: jump)
                }
            }
            .popover(isPresented: $showOutline, arrowEdge: .top) { outline.compactPopover() }
            .alert("操作失败", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
                Button("好") {}
            } message: { Text(actionError ?? "") }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            // Sending a message always jumps to it. Not animated: an animated scroll across a long lazy
            // stack lays out rows it has never measured on every frame and lands on a stale estimate.
            .onChange(of: lastUserMessageId) { old, new in
                guard old != nil, new != nil else { return }
                returnToLatest()
            }
            // 可视高度：布局给滚动区的尺寸本身已不含工具栏和底部输入框，直接用，不再扣边距。
            // 不能用 onScrollGeometryChange 的 containerSize − contentInsets：内容不满一屏时 SwiftUI 为贴底把上方空白算进
            // 顶部内边距，和这里的 minHeight 互相影响会来回跳。
            // Written only when it moved by more than a point, so sub-point layout noise does not re-run this body.
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                if abs(height - viewportHeight) > 1 { viewportHeight = height; StallRecorder.shared.count(.viewportHeight, height) }
            }
            .onScrollPhaseChange { old, phase in
                if phase == .interacting {
                    // A jump or restore gives way at the start of a drag. A window-change hold
                    // allows an open phase so it can keep the row in place after mounting new rows.
                    if let hold = pendingHold, hold.reason != .windowChange { pendingHold = nil }
                }
                switch TimelineUserScroll(from: old, to: phase) {
                case .began: viewport.restCheck?.cancel()
                case .ended: scheduleEdgeCheck()
                case .neither: break
                }
            }
            // Records where the list is for the scroller's tasks; writes no view state and issues no scroll.
            .onScrollGeometryChange(for: TimelineFollowGeometry.self) {
                TimelineFollowGeometry($0, openDisplay: openDisplay)
            } action: { _, geometry in
                if let display = geometry.openDisplay, geometry.viewport > 0, viewport.openGeometry != display {
                    viewport.openGeometry = display
                    SessionOpenPhases.geometry(display)
                }
                if SessionSwitchTrace.enabled, displayedTimeline?.isLoaded == true, geometry.viewport > 0 {
                    SessionSwitchTrace.mark(agentId, "contentGeometry", detail: "rows=\(displayedTimeline?.rows.count ?? 0) available=\(itemCount)")
                    let generation = SessionSwitchTrace.generation(for: agentId)
                    DispatchQueue.main.async { SessionSwitchTrace.mark(agentId, "layoutYield", generation: generation) }
                }
                viewport.offset = geometry.offset
                viewport.height = geometry.viewport
                viewport.contentHeight = geometry.height
            }
            .overlay {
                if host.timelines.isLoading(agentId) && (timeline?.rows.isEmpty ?? true) { ProgressView() }
            }
            // The composer floats over the timeline (inset, not a row below it): the chips row above the input box
            // (用这句, +N −M, 子代理) is transparent, and text scrolls on behind it instead of being cut off above it.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    connectionBanner
                    archivedWorkspaceBanner
                    if agent?.archivedAt != nil {
                        HStack(spacing: 12) {
                            Text("这个会话已归档").foregroundStyle(Theme.muted)
                            Button("取消归档") { Task { try? await host.unarchive(agentId) } }.buttonStyle(.bordered)
                        }
                        .padding()
                    } else {
                        ComposerView(host: host, agentId: agentId, workspace: workspace).equatable()
                    }
                }
                // The stacks above ask the composer's size many times in one layout; it lays out once per width.
                .composerSizeBoundary()
                #if os(macOS)
                // Pin the chip above the inset so follow changes leave the scroll viewport the same size.
                .overlay(alignment: .top) {
                    ZStack {
                        if agent?.archivedAt == nil, !atBottom || reading.historyWindow != nil {
                            ReturnToBottomChip(requests: bottomRequests)
                                .frame(maxWidth: Theme.chatMaxWidth, alignment: .trailing)
                                .padding(.horizontal, 16)
                                .padding(.bottom, 4)
                        }
                    }
                    .alignmentGuide(.top) { $0[.bottom] }
                }
                #else
                .environment(\.scrollToBottom, atBottom && reading.historyWindow == nil ? nil : bottomRequests)
                #endif
            }
        }
        // Replies and Markdown tool previews that arrive or are mounted are parsed, built and measured
        // off the main actor: the history window's rows, or the rows the mounted window draws. A
        // preview mounted before its preparation lands waits for it rather than parse.
        .task(id: PrepareKey(revision: displayedTimeline?.revision, mountedRange: live ? mountedRange : nil)) {
            StallRecorder.shared.count(.timelineRevision)
            if let window = reading.historyWindow {
                // The history holds the whole conversation, so the rows it draws are collected off the
                // main actor.
                let previews = toolPreviews(historyItems(window))
                let rows = await Task.detached(priority: .utility) { previews.rowsDrawn() }.value
                guard !Task.isCancelled else { return }
                await displayCache.renders.prepare(rows, streaming: streamingRowID(of: displayedTimeline))
                return
            }
            liveItems()
            let rows = toolPreviews(displayCache.mounted(reading.window)).rowsDrawn()
            await displayCache.renders.prepare(rows, streaming: streamingRowID(of: timeline))
        }
        // Items arrived, went or were regrouped: the window takes them in, trims back to the tail while
        // following, or stops taking them while the person reads higher up. This writes the window,
        // not what it observes; a trim is made only here, so the same revision keys the follow check.
        .onChange(of: ArrivalKey(revision: timeline?.revision, startSeq: timeline?.startSeq,
                                 collapse: collapseTurns, separateReasoning: autoExpandReasoning,
                                 running: agent?.status == .running)) { old, new in
            guard reading.historyWindow == nil else { return }
            liveItems()
            let list = displayCache.list()
            var window = reading.window
            // An older page can merge the first mounted group into an earlier group.
            // Carry the window across by the old group's first row.
            if let before = old.startSeq, let after = new.startSeq, after < before,
               let first = window.firstID, list.index(first) == nil,
               let replacement = displayCache.regroupedItemID(first) {
                window.firstID = replacement
            }
            reading.window = window.afterArrival(in: list, following: atBottom, visible: viewport.anchor?.id)
        }
        .onChange(of: bottomRequests.count) { returnToLatest() }
        // The joined history follows the history snapshot and the live tail while a reader shows; the
        // join runs off the main actor.
        .onChange(of: HistoryJoinKey(history: history?.revision, live: timeline?.revision, shown: readsJoinedHistory),
                  initial: true) { _, key in
            if key.shown { historyCache.update(history: history, live: timeline) } else { historyCache.stop() }
        }
        .modifier(ToolDetailsPresenter(rows: displayedTimeline?.rows ?? [], selectedID: $toolDetailID))
        .environment(\.hostFileReader, env?.fileReader)
        // The gallery reads the items on screen when a lightbox opens, from the cache that holds them, so
        // the closure changes only with what it captures.
        .onChange(of: galleryInputs, initial: true) { [host, reading, displayCache, historyDisplay] _, _ in
            lightboxGallery.timelinePages = { received in
                let items = reading.historyWindow == nil ? displayCache.currentItems : historyDisplay.currentItems
                return TimelineGalleryContent(reader: reader, detail: detail, expanded: reading.expanded,
                                              sent: host.sentImages, received: received).pages(in: items)
            }
        }
        .onAppear {
            SessionSwitchTrace.mark(agentId, "appear")
            model.keyboard.showTimeline(AgentRef(serverId: host.id, agentId: agentId),
                                        TimelineKeyTarget(scrolls: keyScrolls, bottom: bottomRequests))
            viewport.itemIndex = itemIndexOnScreen()
            if pendingHold == nil { returnToLatest() }
            if let anchor = restoreAnchor {
                restoreAnchor = nil
                // At most 30 frames for the opened list to have a size and rows on screen.
                restoreTask = Task {
                    for _ in 0..<30 where viewport.height <= 0 || viewport.frames.isEmpty {
                        do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                    }
                    restore(anchor)
                }
            }
            reading.restoreOnNextAppearance = false
            if env == nil { env = makeEnvironment() }
            links.model = model
            host.openTimeline(agentId)
            host.clearAttention(agentId)
            if reading.historyWindow != nil { ensureFullHistory(reopening: true) }
        }
        .onDisappear {
            model.keyboard.hideTimeline(AgentRef(serverId: host.id, agentId: agentId), scrolls: keyScrolls)
            reading.atBottom = atBottom && reading.historyWindow == nil
            reading.hasPosition = true
            reading.anchor = viewport.savedAnchor
            reading.firstRowID = timeline?.rows.first?.id
            // Kept as the items mounted now, so the next appearance mounts the same ones (at most
            // 240) rather than everything that arrives while the session is not shown.
            if reading.historyWindow == nil, let first = displayCache.mounted(reading.window).first?.id {
                reading.window = TimelineWindow(firstID: first, count: displayCache.mountedRange.count)
            }
            historyTask?.cancel()
            historyCache.stop()
            restoreTask?.cancel()
            viewport.restCheck?.cancel()
            host.closeTimeline(agentId)
        }
        // The session being watched finished or failed.
        .phoneFeedback(trigger: agent?.status) { old, new in
            guard old == .running else { return nil }
            return new == .error ? .error : new == .idle ? .success : nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .findInSession)) { _ in finding = true; ensureFullHistory() }
        .onReceive(NotificationCenter.default.publisher(for: .showOutline)) { _ in showOutline = true; ensureFullHistory() }
        .onReceive(NotificationCenter.default.publisher(for: .timelineActionError)) { n in
            if let (id, message) = n.object as? (String, String), id == agentId { actionError = message }
        }
        .onReceive(NotificationCenter.default.publisher(for: .scrollToMessage)) { n in
            if let target = n.object as? TimelineNavigationTarget, target.agentId == agentId, target.serverId == host.id {
                history = target.snapshot
                showMessage(target.rowId, snapshot: target.snapshot)
            } else if let id = n.object as? String { showMessage(id) }
        }
        .onChange(of: timeline?.epoch) { _, epoch in
            if let window = reading.historyWindow, let epoch, window.epoch != epoch { returnToLatest(); history = nil }
            if reading.historyWindow != nil, history == nil { ensureFullHistory() }
        }
        .onChange(of: agent?.requiresAttention) { _, needs in if needs == true { host.clearAttention(agentId) } }
    }
}

struct TimelineEnvironment {
    let actions: TimelineActions
    let fileReader: HostFileReader
    let agentTitle: AgentTitleLookup
    let messageSender: MessageSenderLookup
}

/// While running: elapsed time. Official: agent-stream/turn-footer.tsx.
private struct TurnFooter: View {
    let agent: Agent

    var body: some View {
        if agent.status == .running, let start = agent.activeTurnStartedAt {
            // Same spinner, gap and inset as the activity rows above, so the two line up.
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).scaleEffect(0.75).frame(width: 18, height: 18)
                Text(timerInterval: start...Date.distantFuture, countsDown: false).monospacedDigit()
            }
            .font(.ui(size: Theme.code))
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 4)
        } else if agent.status == .error, let e = agent.lastError {
            Banner(level: "error", message: e)
        }
    }
}

// MARK: Permission card

struct PermissionCard: View {
    let host: HostStore
    let agentId: String
    let request: PermissionRequest
    @State private var busy = false
    @State private var answers: [String: String] = [:]
    @State private var error: String?
    /// Questions are asked one at a time (official question form: 下一步 / 提交).
    @State private var step = 0
    @State private var answered = 0

    private var questionList: [JSONValue] { request.input?["questions"]?.arrayValue ?? [] }
    private var stepping: Bool { request.kind == "question" && questionList.count > 1 }
    private var onLastStep: Bool { !stepping || step >= questionList.count - 1 }

    var body: some View {
        if request.kind == "question" { questionForm } else { permissionBody }
    }

    private var permissionBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(request.kind == "plan" ? String(localized: "计划", bundle: AppBuild.resources) : request.title ?? String(localized: "需要权限", bundle: AppBuild.resources))
                .font(.ui(size: Theme.base, weight: .medium))
            if let d = request.description, d != request.title {
                Text(d).font(.ui(size: Theme.base)).foregroundStyle(Theme.muted)
            }
            if request.kind == "plan", let plan = request.planText {
                ScrollView { MarkdownView(text: plan) }.frame(maxHeight: 320)
            } else if let detail = request.detail {
                detailPreview(detail)
            }
            if let error { Text(error).font(.ui(.caption)).foregroundStyle(Theme.destructive) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { Spacer(minLength: 0); permissionButtons(expanded: false) }
                VStack(spacing: 8) { permissionButtons(expanded: true) }
            }
        }
        .padding(14)
        .background(Theme.surface1, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.dotWarning.opacity(0.5)))
        .phoneFeedback(.success, trigger: answered)
    }

    private func permissionButtons(expanded: Bool) -> some View {
        ForEach(buttons, id: \.id) { action in
            Button {
                respond(action)
            } label: {
                Label(action.label, systemImage: action.behavior == "deny" ? "xmark" : "checkmark")
                    .fixedSize(horizontal: !expanded, vertical: true)
                    .frame(maxWidth: expanded ? .infinity : nil)
            }
            .buttonStyle(.bordered)
            .tint(action.behavior == "deny" ? nil : Theme.accent)
            .if(action.behavior != "deny" && action.variant != "secondary") { $0.buttonStyle(.borderedProminent) }
            .mobileProminentControlSize()
            .disabled(busy)
        }
    }

    private var buttons: [PermissionAction] {
        if !request.actions.isEmpty { return request.actions }
        if request.kind == "question" {
            return [PermissionAction(id: "reject", label: String(localized: "跳过", bundle: AppBuild.resources), behavior: "deny", variant: "secondary"),
                    PermissionAction(id: "accept", label: String(localized: "提交", bundle: AppBuild.resources), behavior: "allow", variant: "primary")]
        }
        return [PermissionAction(id: "reject", label: String(localized: "拒绝", bundle: AppBuild.resources), behavior: "deny", variant: "secondary"),
                PermissionAction(id: "accept", label: request.kind == "plan" ? String(localized: "执行", bundle: AppBuild.resources) : String(localized: "允许", bundle: AppBuild.resources), behavior: "allow", variant: "primary")]
    }

    @ViewBuilder private func detailPreview(_ d: ToolCallDetail) -> some View {
        switch d {
        case .shell(let command, _, _, _): CodeBlock(code: "$ " + command)
        case .edit(_, let old, let new, let unified): DiffView(diff: unified ?? DiffView.fallback(old: old ?? "", new: new ?? ""), maxHeight: 200)
        case .write(let path, let content): CodeBlock(code: path + "\n\n" + String((content ?? "").prefix(1500)))
        default: if let input = request.input { CodeBlock(code: String(input.description.prefix(1500))) }
        }
    }

    // MARK: Question form (official components/question-form-card.tsx)

    /// `kind == "question"`: `input.questions[{question, header, multiSelect, options[{label, description}]}]`.
    /// Layout like the official card: question tabs (when several), the question, option rows, an answer field,
    /// then 跳过 and 下一题 / 提交 — no repeated title or option summary above it.
    private var questionForm: some View {
        let qs = questionList
        let index = min(step, max(qs.count - 1, 0))
        return VStack(alignment: .leading, spacing: 12) {
            if stepping { questionTabs(qs, index: index) }
            if qs.indices.contains(index) { questionBlock(qs[index]) }
            if let error { Text(error).font(.ui(size: Theme.base - 2)).foregroundStyle(Theme.destructive) }
            questionActions
        }
        .padding(14)
        .phoneFeedback(.success, trigger: answered)
    }

    private func header(_ q: JSONValue) -> String { q["header"]?.stringValue ?? q["question"]?.stringValue ?? "" }

    /// One row of question tabs; scrolls sideways only when they do not fit.
    private func questionTabs(_ qs: [JSONValue], index: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            questionTabRow(qs, index: index)
            ScrollView(.horizontal, showsIndicators: false) { questionTabRow(qs, index: index) }
        }
    }

    private func questionTabRow(_ qs: [JSONValue], index: Int) -> some View {
            HStack(spacing: 6) {
                ForEach(Array(qs.enumerated()), id: \.offset) { i, q in
                    let done = !(answers[header(q)] ?? "").isEmpty
                    Button { step = i } label: {
                        HStack(spacing: 4) {
                            if done { Image(systemName: "checkmark").font(.ui(size: Theme.base - 4, weight: .semibold)) }
                            Text(header(q)).lineLimit(1)
                        }
                        .font(.ui(size: Theme.base - 1, weight: i == index ? .medium : .regular))
                        .foregroundStyle(i == index ? Theme.foreground : Theme.muted)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(i == index ? Theme.surface2 : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border))
                    }
                    .buttonStyle(.plain)
                }
            }
    }

    @ViewBuilder private func questionBlock(_ q: JSONValue) -> some View {
        let key = header(q)
        let multi = q["multiSelect"]?.boolValue == true
        VStack(alignment: .leading, spacing: 8) {
            QuestionPrompt(text: q["question"]?.stringValue ?? key)
            QuestionSectionLabel(title: "回答")
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array((q["options"]?.arrayValue ?? []).enumerated()), id: \.offset) { _, o in
                    optionRow(o, key: key, multi: multi)
                }
            }
            TextField("其他回答", text: Binding(get: { answers[key] ?? "" }, set: { answers[key] = $0 }), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.ui(size: Theme.base))
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Theme.surface0, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.border))
        }
    }

    private func optionRow(_ o: JSONValue, key: String, multi: Bool) -> some View {
        let label = o["label"]?.stringValue ?? ""
        // Shown in Chinese with a tag; the answer still sends the option's own label.
        let recommended = label.hasSuffix("(Recommended)")
        let shown = recommended ? String(label.dropLast("(Recommended)".count)).trimmingCharacters(in: .whitespaces) : label
        let picked = answers[key]?.components(separatedBy: ", ").contains(label) == true
        return Button {
            if multi {
                var set = Set(answers[key]?.components(separatedBy: ", ").filter { !$0.isEmpty } ?? [])
                if picked { set.remove(label) } else { set.insert(label) }
                answers[key] = set.sorted().joined(separator: ", ")
            } else {
                answers[key] = label
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: multi ? (picked ? "checkmark.square.fill" : "square") : (picked ? "largecircle.fill.circle" : "circle"))
                    .font(.ui(size: Theme.base + 1))
                    .foregroundStyle(picked ? Theme.accent : Theme.muted)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(shown).font(.ui(size: Theme.base)).foregroundStyle(Theme.foreground)
                        if recommended {
                            Text("推荐").font(.ui(size: Theme.base - 4, weight: .medium))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Theme.accent.opacity(0.15), in: Capsule())
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    if let d = o["description"]?.stringValue, !d.isEmpty {
                        Text(d).font(.ui(size: Theme.base - 2)).foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(picked ? Theme.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 跳过 and 下一题 / 提交, equal width so neither wraps on a phone (official: dismiss + primary).
    private var questionActions: some View {
        let skip = buttons.first { $0.behavior == "deny" }
        let submit = buttons.first { $0.behavior != "deny" }
        return HStack(spacing: 10) {
            if let skip {
                Button { respond(skip) } label: {
                    Label(skip.label, systemImage: "xmark").frame(maxWidth: .infinity)
                }
                .buttonStyle(QuestionButtonStyle(primary: false))
            }
            if !onLastStep {
                Button { step += 1 } label: { Text("下一题").frame(maxWidth: .infinity) }
                    .buttonStyle(QuestionButtonStyle(primary: true))
            } else if let submit {
                Button { respond(submit) } label: {
                    Label(submit.label, systemImage: "checkmark").frame(maxWidth: .infinity)
                }
                .buttonStyle(QuestionButtonStyle(primary: true))
            }
        }
        .disabled(busy)
    }

    private func respond(_ action: PermissionAction) {
        busy = true
        var response: [String: JSONValue] = ["behavior": .string(action.behavior)]
        if !request.actions.isEmpty { response["selectedActionId"] = .string(action.id) }
        if action.behavior == "deny" {
            response["message"] = request.kind == "question" ? "Dismissed by user" : "Denied by user"
        } else if request.kind == "question", var input = request.input?.objectValue {
            input["answers"] = .object(answers.mapValues { .string($0) })
            response["updatedInput"] = .object(input)
        }
        Task {
            do {
                try await host.respond(to: request, agentId: agentId, response: response)
                answered += 1
            } catch { self.error = "\(error)" }
            busy = false
        }
    }
}

/// PASEO_LAYOUT_DEBUG=1: prints the width of the reading column and of every timeline item as it changes,
/// to find what widens the timeline on iPhone.
struct LayoutProbe: ViewModifier {
    static let on = ProcessInfo.processInfo.environment["PASEO_LAYOUT_DEBUG"] == "1"
    let label: String

    func body(content: Content) -> some View {
        if Self.on {
            content.onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in
                print("[layout] \(label) width \(Int(w))")
            }
        } else {
            content
        }
    }
}


/// The centred reading column, applied to each timeline row (not around the lazy stack; see AgentView.body).
struct ReadingColumn: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: Theme.chatMaxWidth, alignment: .leading)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity)
    }
}

/// Question form buttons: one size, one line, filled accent for the primary action.
struct QuestionButtonStyle: ButtonStyle {
    let primary: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.ui(size: Theme.base, weight: .medium))
            .lineLimit(1)
            .padding(.vertical, 9)
            .padding(.horizontal, 12)
            .foregroundStyle(primary ? Color.white : Theme.foreground)
            .background(primary ? Theme.accent : Theme.surface2, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(primary ? .clear : Theme.border))
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.5)
    }
}

/// Opening a session replaces the implicit tail with an explicit window over the same items.
/// Restarting preparation then cancels the work the replacement still sees in flight.
private struct PrepareKey: Equatable {
    let revision: Int?
    let mountedRange: Range<Int>?
}

/// What changes the live display items: new rows, the display settings, a turn starting or ending.
private struct ArrivalKey: Equatable {
    let revision: Int?
    let startSeq: Int?
    let collapse: Bool
    let separateReasoning: Bool
    let running: Bool
}

/// What the joined history is made from, and whether a reader shows it.
private struct HistoryJoinKey: Equatable {
    let history: Int?
    let live: Int?
    let shown: Bool
}

/// What find and the history window's edges search: the whole conversation joined to the live tail, as
/// the last finished join made it; the live timeline when there is no history. A view that reads
/// `timeline` observes the join, so only that view runs again when a join finishes.
@MainActor struct SearchSource {
    let joins: TimelineHistoryCache
    let hasHistory: Bool
    let host: HostStore
    let agentId: String

    var timeline: AgentTimeline? {
        hasHistory ? joins.joined ?? host.timelines[agentId] : host.timelines[agentId]
    }
}

/// Find in the session: searches the whole conversation off the main actor whenever the query or the
/// searched timeline changes, then shows the newest match.
private struct FindBar: View {
    let source: SearchSource
    @Binding var query: String
    @Binding var finding: Bool
    @Binding var matches: [String]
    @Binding var matchIndex: Int
    let loading: Bool
    let step: (Int) -> Void
    /// Brings the current match into view.
    let jump: () -> Void

    var body: some View {
        #if DEBUG
        let _ = TimelineScrollMetrics.active?.count("findBarBody")
        #endif
        let searched = source.timeline
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
            TextField("在会话中查找", text: $query).textFieldStyle(.plain).frame(width: 220)
                .onSubmit { step(1) }
            if loading { ProgressView().controlSize(.mini) }
            Text(matches.isEmpty ? (query.isEmpty ? "" : "无结果") : "\(min(matchIndex, matches.count - 1) + 1)/\(matches.count)")
                .font(.ui(size: 12)).foregroundStyle(Theme.muted).monospacedDigit()
            Button { step(-1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain).disabled(matches.isEmpty)
                .accessibilityLabel("上一个结果")
            Button { step(1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.plain).disabled(matches.isEmpty)
                .accessibilityLabel("下一个结果")
            Button { finding = false; query = "" } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                .accessibilityLabel("关闭查找")
        }
        .font(.ui(size: 13))
        .padding(.horizontal, 14).frame(height: 36)
        .compatibleGlassEffect(in: Capsule())
        .padding(.top, 8)
        .task(id: "\(query)|\(searched?.revision ?? 0)") {
            let trimmed = query.trimmingCharacters(in: .whitespaces).lowercased()
            let rows = searched?.rows ?? []
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            let found = await Task.detached(priority: .userInitiated) {
                TimelineSearch.matches(trimmed, in: rows)
            }.value
            guard !Task.isCancelled else { return }
            // Written only when they differ: the session view draws the current match.
            if matches != found { matches = found }
            let newest = max(found.count - 1, 0)
            if matchIndex != newest { matchIndex = newest }
            jump()
        }
        .onKeyPress(.escape) { finding = false; return .handled }
    }
}

/// The history window's top edge: a way to the rows above it while the joined history has any, and
/// back to the newest message.
private struct HistoryWindowTop: View {
    let source: SearchSource
    let window: AgentTimeline
    let show: (String) -> Void
    let returnToLatest: () -> Void

    var body: some View {
        HStack {
            if let first = window.rows.first?.id, let sourceFirst = source.timeline?.rows.first?.id, first != sourceFirst {
                Button("加载更早") { show(first) }
            }
            Spacer()
            Button("返回最新消息") { returnToLatest() }
        }
    }
}

/// The history window's bottom edge: a way to the rows below it while the joined history has any.
private struct HistoryWindowBottom: View {
    let source: SearchSource
    let window: AgentTimeline
    let show: (String) -> Void

    var body: some View {
        if let last = window.rows.last?.id, let sourceLast = source.timeline?.rows.last?.id, last != sourceLast {
            Button("加载更多") { show(last) }.frame(maxWidth: .infinity)
        }
    }
}

/// The sent messages of the whole conversation, for the outline popover. Drawn from the turn starts
/// the history store keeps, so a pass reads that short list, not every row.
struct SessionOutline: View {
    let history: TimelineHistoryCache
    let loading: Bool
    let select: (String) -> Void

    private var prompts: [TimelineRow] {
        history.turnStarts.filter { if case .userMessage = $0.item { true } else { false } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("提问大纲").font(.ui(size: 13, weight: .medium))
                Spacer()
                if loading { ProgressView().controlSize(.mini) }
            }
            .padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(prompts) { r in
                        Button {
                            select(r.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                if case .userMessage(let t, _) = r.item { Text(t).lineLimit(2).font(.ui(size: 13)) }
                                if let ts = r.timestamp { Text(formatTimestamp(ts)).font(.ui(size: 11)).foregroundStyle(Theme.extraMuted) }
                            }
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 6)
            }
        }
        #if os(iOS)
        .frame(width: 340, height: 460)
        #else
        .frame(width: 380, height: 460)
        #endif
    }
}

/// What the gallery's closure captures: the detail setting and the file reader's scope.
private struct GalleryInputs: Equatable {
    let detail: TimelineDetail
    let scope: String?
}

struct TimelineNavigationTarget {
    let serverId: String
    let agentId: String
    let rowId: String
    let snapshot: AgentTimeline
}
