// The picker and search stay in place while the active list scrolls.
import PaseoKit
import SwiftUI
import ImageIO

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Binding var showSettings: Bool
    @Binding var showAddHost: Bool
    @State private var expandedAll: Set<String> = []
    /// 仅 DEBUG 截图用（PASEO_HOVER_GROUP）：让这个分组标题显示成悬停状态。日常悬停状态在每个标题自己的 HoverReader 里。
    @State private var forcedHoverGroup: String?
    /// 拖动排序时鼠标所在的目标（项目分组 id，或工作区行的 rowKey），用来画插入提示线。
    @State private var dropTarget: String?
    @State private var renamingWorkspace: Workspace?
    @State private var archivingWorkspace: Workspace?
    @State private var labelingWorkspace: Workspace?
    @State private var renamingAgent: AgentRef?
    @State private var newName = ""
    @State private var archivingAgent: AgentRef?
    @State private var sessionError: String?
    @State private var editingProject: ProjectEditTarget?
    /// A project group being removed from Paseo: its project on every machine it is on (official sidebar removes them all).
    @State private var removingProject: (name: String, targets: [ProjectEditTarget])?
    @State private var removeError: String?
    /// Comma-separated nav rows hidden from the sidebar (official sidebar navigation settings).
    @AppStorage("sidebar.hiddenNav", store: AppDefaults.store) private var hiddenNavRaw = ""
    private var hiddenNav: Set<String> { Set(hiddenNavRaw.split(separator: ",").map(String.init)) }
    /// Holding ⌘ shows the ⌘1…9 targets (official row shortcut badges).
    @State private var commandHeld = false
    #if os(macOS)
    @State private var flagsMonitor: Any?
    #endif

    private static let rowsPerGroup = 8
    /// 项目操作统一紧凑尺寸，避免 iPad 的按钮撑高标题并挤压项目名称。
    private let projectActionSize: CGFloat = 22
    #if os(iOS)
    /// iPad: the sidebar has a toolbar row (sidebar toggle) — put the title there instead of a second row.
    /// By device, not size class: the sidebar column reports compact even on a full-screen iPad.
    private var titleInToolbar: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    #else
    private let titleInToolbar = false
    #endif

    /// 和官方 Paseo 区分开：整体作为产品名，同字号同粗细。
    private func appTitle(size: CGFloat) -> some View {
        Text(AppBuild.isDevelopment ? "Paseo Native DEV" : "Paseo Native").font(.ui(size: size)).lineLimit(1)
    }

    var body: some View {
        // The reader lets the keyboard's highlight keep its row in view.
        dialogs(ScrollViewReader { proxy in
            sidebarContent
                .background { NavSidebarFollower(proxy: proxy, expandedAll: $expandedAll, rowsPerGroup: Self.rowsPerGroup) }
        })
            // Zed's panel background in place of the system's translucent sidebar.
            .background(Theme.surfaceSidebar)
            .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 420)
    }

    /// The session list with its toolbar and the macOS key and debug hooks.
    @ViewBuilder private var sidebarContent: some View {
        @Bindable var model = model
        // Derived in the store once per change of the sessions; this body only looks things up in it.
        let presentation = model.sidebarPresentation
        let lists = presentation.lists
        VStack(spacing: 8) {
            let count = model.inbox.waitingCount
            let workshop = String(localized: "Karkhana", bundle: AppBuild.resources)
            let sessions = String(localized: "Sessions", bundle: AppBuild.resources)
            Picker("Sidebar", selection: $model.sidebarTab) {
                Text(count == 0 ? workshop : "\(workshop) \(count)").tag(SidebarTab.karkhana)
                Text(lists.sessionsBadge.isEmpty ? sessions : "\(sessions) \(lists.sessionsBadge)").tag(SidebarTab.sessions)
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding(.horizontal, 12).padding(.top, 6)
            SearchCapsule(text: $model.search).padding(.horizontal, 12)
            sidebarScroll(presentation)
        }
        .task { await model.runSidebar() }
    }

    private func sidebarScroll(_ presentation: AppModel.SidebarPresentation) -> some View {
        let lists = presentation.lists
        let content = lists.content
        let groups = content.groups
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if model.sidebarTab == .karkhana {
                    inboxRow.disabled(!model.inbox.isShown)
                } else {
                    #if os(iOS)
                    if !titleInToolbar {
                        appTitle(size: 26).padding(.horizontal, 16).padding(.bottom, 8)
                    }
                    filterBar.padding(.bottom, 2)
                    #else
                    SidebarFilterLine(hidden: content.hidden)
                    #endif
                }

                // An empty list before the saved hosts are read is not "no machines yet".
                if model.hosts.isEmpty && model.savedHostsApplied {
                    emptyState
                }
                let auto = content.autoAliases
                let kids = content.workspaceSessions
                let activities = content.activities
                let unread = content.unread
                let shortcuts = commandHeld ? lists.shortcuts : [:]
                ForEach(groups) { group in
                    if group.isKarkhana {
                        let collapsed = presentation.collapsedWorkshopGroups[group.id]
                        let visible: [SessionGroup.Row] = if let collapsed {
                            collapsed.viewedChat.map { [$0] } ?? []
                        } else {
                            group.rows
                        }
                        workshopHeader(group, collapsed: collapsed)
                        ForEach(visible, id: \.ref) { row in
                            workshopRow(row, key: group.rowKey(row), label: lists.seatLabels[row.ref],
                                        activities: activities, shortcuts: shortcuts)
                        }
                    } else {
                        let isCollapsed = model.collapsedGroups.contains(group.id) && model.search.isEmpty
                        Section {
                            groupRows(group, auto: auto, kids: kids, activities: activities, shortcuts: shortcuts,
                                      newSessionTargets: sessionTargets(group, in: content), isCollapsed: isCollapsed)
                        } header: {
                            groupHeader(group, all: groups, auto: auto, unread: AppModel.unread(in: group, index: unread),
                                        content: content, isCollapsed: isCollapsed)
                        }
                    }
                }
                if lists.noMatches || (groups.isEmpty && !model.hosts.isEmpty
                    && (!model.labelFilter.isEmpty || model.hostFilter != nil)) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("没有匹配的会话").font(.ui(size: 13)).foregroundStyle(Theme.muted)
                        Button("清除搜索和筛选") {
                            model.search = ""
                            if model.sidebarTab == .sessions { model.labelFilter = []; model.hostFilter = nil }
                        }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                    .padding(16)
                }
                Color.clear.frame(height: 96)
            }
        }
        .scrollIndicators(.never)
        .overlay(alignment: .bottom) { bottomBar }
        #if os(iOS)
        .toolbar {
            if titleInToolbar {
                ToolbarItem(placement: .topBarLeading) {
                    appTitle(size: 22).fixedSize()
                }
                .compatibleSharedBackgroundHidden()
            }
        }
        #endif
        #if os(macOS)
        .onAppear {
            flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { e in
                let held = e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
                if held != commandHeld { commandHeld = held }
                return e
            }
        }
        .onDisappear { if let m = flagsMonitor { NSEvent.removeMonitor(m) } }
        .task {
            #if DEBUG
            // PASEO_HOVER_GROUP=1 shows the first group in its hover state, for screenshots.
            // PASEO_COLLAPSE_ALL=1 starts with every group collapsed.
            if ProcessInfo.processInfo.environment["PASEO_COLLAPSE_ALL"] == "1" {
                try? await Task.sleep(for: .seconds(4))
                model.setCollapsedGroups(Set(model.sidebar.groups.map(\.id)))
            }
            // PASEO_DIAGNOSTICS_OUT=<path> writes the 「导出诊断信息」 report there once the machines have connected.
            if let path = ProcessInfo.processInfo.environment["PASEO_DIAGNOSTICS_OUT"] {
                try? await Task.sleep(for: .seconds(10))
                try? await DiagnosticsReport.build(model: model).write(toFile: path, atomically: true, encoding: .utf8)
            }
            if ProcessInfo.processInfo.environment["PASEO_HOVER_GROUP"] == "1" {
                try? await Task.sleep(for: .seconds(4))
                forcedHoverGroup = model.sidebar.groups.first?.id
            }
            #endif
        }
        #endif
    }

    /// Rename, archive and project dialogs, attached separately so each part of the view type-checks on its own.
    private func dialogs(_ content: some View) -> some View {
        content
        .workspaceDialogs(renaming: $renamingWorkspace, archiving: $archivingWorkspace, labeling: $labelingWorkspace)
        .alert("重命名会话", isPresented: Binding(get: { renamingAgent != nil }, set: { if !$0 { renamingAgent = nil } })) {
            TextField("名字", text: $newName)
            Button("取消", role: .cancel) {}
            Button("保存") {
                if let r = renamingAgent, let h = model.host(r.serverId) { Task { try? await h.rename(r.agentId, to: newName) } }
            }
        }
        // 用 alert 而不是 confirmationDialog：iPhone 上后者锚定在整个侧栏，弹出来宽度不对。
        .alert("归档这个会话？", isPresented: Binding(get: { archivingAgent != nil }, set: { if !$0 { archivingAgent = nil } })) {
            Button("取消", role: .cancel) {}
            Button("归档", role: .destructive) {
                if let r = archivingAgent, let h = model.host(r.serverId) { archiveAgent(r, on: h) }
            }
        } message: {
            Text(archivingAgent.flatMap { model.agent($0) }?.status == .running ? "它还在运行，归档会停止它。" : "归档后可以在会话历史里找回。")
        }
        .sheet(item: $editingProject) { t in ProjectEditSheet(host: t.host, project: t.project) }
        .alert("新建会话失败", isPresented: Binding(get: { sessionError != nil }, set: { if !$0 { sessionError = nil } })) {
            Button("好") {}
        } message: { Text(sessionError ?? "") }
        .alert("从 Paseo 移除「\(removingProject?.name ?? "")」？", isPresented: Binding(get: { removingProject != nil }, set: { if !$0 { removingProject = nil } })) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                guard let targets = removingProject?.targets else { return }
                Task {
                    for t in targets {
                        do { try await t.host.removeProject(t.project.id) } catch { removeError = t.host.label + "：\(error)" }
                    }
                }
            }
        } message: {
            let machines = removingProject?.targets.count ?? 0
            Text((machines > 1 ? String(localized: "会从 \(machines) 台机器上一起移除。", bundle: AppBuild.resources) : "") + String(localized: "里面的工作区和会话会一起归档，正在运行的会被停止；磁盘上的文件不会删除。", bundle: AppBuild.resources))
        }
        .alert("移除项目失败", isPresented: Binding(get: { removeError != nil }, set: { if !$0 { removeError = nil } })) {
            Button("好") {}
        } message: { Text(removeError ?? "") }
    }

    // MARK: Filter bar

    /// The phone and iPad's host filter, destination icons and grouping menu; the Mac has these in its menu bar.
    private var filterBar: some View {
        HStack(spacing: 4) {
            Menu {
                Button { model.hostFilter = nil } label: { check(String(localized: "全部主机", bundle: AppBuild.resources), model.hostFilter == nil) }
                Divider()
                ForEach(model.hosts) { h in
                    Button { model.hostFilter = h.id } label: { check(h.label, model.hostFilter == h.id) }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(model.hostFilter.flatMap { model.host($0)?.label } ?? String(localized: "全部主机", bundle: AppBuild.resources))
                        .lineLimit(1)
                    Image(systemName: "chevron.down").font(.ui(size: 10, weight: .semibold))
                }
                .mobileTouchTarget()
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if !hiddenNav.contains("history") { navIcon("clock.arrow.circlepath", String(localized: "会话历史", bundle: AppBuild.resources), .history) }
            if !hiddenNav.contains("schedules") { navIcon("calendar", String(localized: "计划任务", bundle: AppBuild.resources), .schedules) }
            navIcon("square.grid.2x2", String(localized: "会话总览", bundle: AppBuild.resources), .overview)
            Menu {
                Picker("分组", selection: SidebarOrderSettings.grouping(model)) {
                    ForEach(SidebarGrouping.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
                Picker("排序", selection: SidebarOrderSettings.sort(model)) {
                    ForEach(SidebarSort.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
                Menu("侧栏显示") {
                    ForEach([("history", String(localized: "会话历史", bundle: AppBuild.resources)), ("schedules", String(localized: "计划任务", bundle: AppBuild.resources))], id: \.0) { id, title in
                        Button { toggleNav(id) } label: { check(title, !hiddenNav.contains(id)) }
                    }
                }
                if !model.allLabels.isEmpty {
                    Section("按标签筛选") {
                        ForEach(model.allLabels) { l in
                            Button { toggleLabel(l.id) } label: { check(l.name, model.labelFilter.contains(l.id)) }
                        }
                        Button { toggleLabel("") } label: { check(String(localized: "无标签", bundle: AppBuild.resources), model.labelFilter.contains("")) }
                        if !model.labelFilter.isEmpty { Button("清除筛选") { model.labelFilter = [] } }
                    }
                }
            } label: {
                Image(systemName: model.labelFilter.isEmpty ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                    .frame(width: 28, height: 28).mobileTouchTarget()
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("分组、排序和筛选")
            .accessibilityLabel("分组、排序和筛选")
        }
        .font(.ui(size: 13))
        .foregroundStyle(Theme.muted)
        .padding(.leading, 16)
        .padding(.trailing, 10)
    }

    /// The Inbox count is independent of chat search and Sessions filters.
    private var inboxRow: some View {
        #if os(iOS)
        let selected = UIDevice.current.userInterfaceIdiom != .phone && model.destination == .inbox
        #else
        let selected = model.destination == .inbox
        #endif
        let count = model.inbox.waitingCount
        return Button { model.openInbox() } label: {
            HStack(spacing: 8) {
                Image(systemName: "tray").font(.ui(size: 13)).frame(width: 18)
                Text("Inbox").font(.ui(size: 13))
                Spacer()
                if count > 0 {
                    Text("\(count)").font(.ui(size: 11, weight: .medium)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Theme.accent, in: Capsule())
                }
            }
            .foregroundStyle(Theme.foreground)
            .padding(.horizontal, 10).frame(height: inboxNavigationRowHeight)
            .background(selected ? Theme.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 2)
        .help("Inbox (⌘I)")
    }

    private func workshopHeader(_ group: SessionGroup, collapsed: AppModel.CollapsedWorkshopGroup?) -> some View {
        // The chevron, page link and new discussion each have their own hit area.
        HStack(spacing: 6) {
            if group.holdsSeats {
                seatsRow.disabled(!model.inbox.isShown)
            } else {
                Button { model.toggleGroupCollapsed(group.id) } label: {
                    Text(group.name).foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, minHeight: inboxNavigationRowHeight, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, 10)
                WorkshopDiscussionButton().labelStyle(.iconOnly)
                    .buttonStyle(.plain).disabled(!model.inbox.isShown)
            }
            if let collapsed, let next = collapsed.firstWaitingChat {
                Button {
                    model.expandGroup(group.id)
                    model.openSeatSession(next)
                } label: {
                    groupAttentionBadge(collapsed.waitingCount)
                        .foregroundStyle(Theme.muted)
                        .mobileTouchTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Chats that need you", bundle: AppBuild.resources))
                .accessibilityValue(Text("\(collapsed.waitingCount)"))
            }
            Button { model.toggleGroupCollapsed(group.id) } label: {
                Image(systemName: "chevron.right")
                    .font(.ui(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(collapsed == nil ? 90 : 0))
                    .foregroundStyle(Theme.muted)
                    .frame(width: projectActionSize, height: projectActionSize)
                    .mobileTouchTarget()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(workshopChevronLabel(projects: group.holdsSeats, collapsed: collapsed != nil))
        }
        .font(.ui(size: Theme.base))
        .frame(minHeight: inboxNavigationRowHeight)
        .padding(.horizontal, 8)
        .padding(.bottom, group.holdsSeats ? 2 : 0)
    }

    private func workshopChevronLabel(projects: Bool, collapsed: Bool) -> Text {
        if projects {
            return collapsed ? Text("Expand Projects", bundle: AppBuild.resources)
                : Text("Collapse Projects", bundle: AppBuild.resources)
        }
        return collapsed ? Text("Expand Discussions", bundle: AppBuild.resources)
            : Text("Collapse Discussions", bundle: AppBuild.resources)
    }

    /// The seats' page, under the inbox and shown with it.
    private var seatsRow: some View {
        #if os(iOS)
        let selected = UIDevice.current.userInterfaceIdiom != .phone && model.destination == .seats
        #else
        let selected = model.destination == .seats
        #endif
        return Button { model.openSeats() } label: {
            HStack(spacing: 8) {
                Image(systemName: "person.3").font(.ui(size: 12)).frame(width: 18)
                Text("Projects").font(.ui(size: 13))
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(Theme.muted)
            }
            .foregroundStyle(Theme.foreground)
            .padding(.horizontal, 10).frame(height: inboxNavigationRowHeight)
            .background(selected ? Theme.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Projects, decisions and Karigars")
    }

    private func groupAttentionBadge(_ count: Int) -> some View {
        HStack(spacing: 3) {
            Circle().fill(Theme.accent).frame(width: 5, height: 5)
            Text("\(count)").monospacedDigit()
        }
        .font(.ui(size: 11, weight: .medium))
        .padding(.horizontal, 6).frame(minHeight: 24)
        .background(Theme.accent.opacity(0.1), in: Capsule())
    }

    private var inboxNavigationRowHeight: CGFloat {
        #if os(iOS)
        44
        #else
        30
        #endif
    }

    /// History, schedules and the overview as icons beside the filter.
    private func navIcon(_ icon: String, _ title: String, _ destination: Destination) -> some View {
        #if os(iOS)
        // 手机返回的是导航入口，保留的详情页不代表当前仍在该页面；iPad 分栏才显示选中项。
        let selected = UIDevice.current.userInterfaceIdiom != .phone && model.destination == destination
        #else
        let selected = model.destination == destination
        #endif
        return Button {
            model.destination = destination
            // 返回侧栏后再次点同一入口，destination 不变，也要重新展开详情。
            model.revealDetail += 1
        } label: {
            Image(systemName: icon)
                .font(.ui(size: 14))
                .foregroundStyle(selected ? Theme.foreground : Theme.muted)
                .frame(width: 28, height: 28)
                .mobileTouchTarget()
                .background(selected ? Theme.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    private func toggleNav(_ id: String) {
        var s = hiddenNav
        if s.contains(id) { s.remove(id) } else { s.insert(id) }
        hiddenNavRaw = s.sorted().joined(separator: ",")
    }

    private func toggleLabel(_ id: String) {
        if model.labelFilter.contains(id) { model.labelFilter.remove(id) } else { model.labelFilter.insert(id) }
    }

    @ViewBuilder private func check(_ title: String, _ on: Bool) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }

    // MARK: Groups

    /// 只有按项目分组、没在搜索时能拖动排序（置顶分组和按状态分组的顺序不由手动决定）。
    private func canReorder(_ group: SessionGroup) -> Bool {
        guard model.search.isEmpty, case .project = model.grouping, case .project = group.kind else { return false }
        return true
    }
    // 拖动的内容是一段文字：项目「\u{1}p\u{1}分组 id」，工作区行「\u{1}w\u{1}分组 id\u{1}rowKey」
    static func projectPayload(_ id: String) -> String { "\u{1}p\u{1}" + id }
    static func rowPayload(_ group: String, _ key: String) -> String { "\u{1}w\u{1}" + group + "\u{1}" + key }
    static func parseProjectPayload(_ s: String) -> String? {
        let p = s.split(separator: "\u{1}", omittingEmptySubsequences: false)
        return p.count == 3 && p[1] == "p" ? String(p[2]) : nil
    }
    static func parseRowPayload(_ s: String) -> (String, String)? {
        let p = s.split(separator: "\u{1}", omittingEmptySubsequences: false)
        return p.count == 4 && p[1] == "w" ? (String(p[2]), String(p[3])) : nil
    }

    @ViewBuilder private func groupHeader(_ group: SessionGroup, all: [SessionGroup], auto: [String: String],
                                          unread: [AgentRef], content: SidebarContent, isCollapsed: Bool) -> some View {
        #if DEBUG
        let _ = SidebarLayoutCounters.groupCount += 1
        #endif
        // Not a Button: the 「+」 and 「⋯」 inside must stay separately clickable.
        // 悬停状态放在标题自己的 HoverReader 里：滚动时标题从鼠标下经过会频繁切换悬停，挂在整个侧栏上会让侧栏每次都整体重算（掉帧）。
        HoverReader(forced: forcedHoverGroup == group.id) { hovered in
            // Project icon and name; hovering swaps the icon for the collapse chevron and shows 「+」 and 「⋯」 (official sidebar).
            #if os(iOS)
            // 触屏保留项目图标；点击标题即可展开，不用箭头替换图标。
            let showChevron = false
            #else
            let showChevron = hovered
            #endif
            HStack(spacing: 8) {
                ZStack {
                    groupIcon(group).opacity(showChevron ? 0 : 1)
                    Image(systemName: "chevron.right").font(.ui(size: 10, weight: .semibold)).foregroundStyle(Theme.muted)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .opacity(showChevron ? 1 : 0)
                }
                .frame(width: 16, height: 16)
                Text(group.name).font(.ui(size: Theme.base)).foregroundStyle(Theme.muted).lineLimit(1)
                if model.hosts.count > 1, !group.hostLabel.isEmpty {
                    if case .project = group.kind, let c = HostColor.color(for: group.serverId) { Circle().fill(c).frame(width: 6, height: 6) }
                    Text(group.hostLabel).font(.ui(size: Theme.base - 2)).foregroundStyle(Theme.extraMuted).lineLimit(1)
                }
                Spacer(minLength: 4)
                if let next = unread.first {
                    Button {
                        model.expandGroup(group.id)
                        model.open(next)
                        model.revealDetail += 1
                    } label: {
                        groupAttentionBadge(unread.count)
                    }
                    .buttonStyle(.plain)
                    .help("查看新回复")
                    .accessibilityLabel(String(localized: "\(unread.count) 个会话有新回复，点击查看", bundle: AppBuild.resources))
                }
                // Touch screens have no hover: show 「+」「⋯」 all the time instead of hiding them behind it.
                #if os(macOS)
                let showActions = hovered
                #else
                let showActions = true
                #endif
                if showActions {
                    let targets = sessionTargets(group, in: content)
                    if targets.count > 1 {
                        // The project is on several machines: pick where the session runs.
                        Menu {
                            Section("在哪台机器上新建工作区") {
                                ForEach(targets, id: \.host.id) { t in Button(t.host.label) { start(t) } }
                            }
                        } label: {
                            Image(systemName: "plus").font(.ui(size: 12, weight: .medium)).frame(width: projectActionSize, height: projectActionSize).contentShape(Rectangle())
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .help("在此项目新建工作区")
                        .accessibilityLabel("在此项目新建工作区，选择机器")
                    } else if let t = targets.first {
                        Button { start(t) } label: {
                            Image(systemName: "plus").font(.ui(size: 12, weight: .medium)).frame(width: projectActionSize, height: projectActionSize).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("在此项目新建工作区")
                        .accessibilityLabel("在此项目新建工作区")
                    }
                    Menu { groupMenu(group, all: all, auto: auto, content: content) } label: {
                        Image(systemName: "ellipsis").font(.ui(size: 12, weight: .medium)).frame(width: projectActionSize, height: projectActionSize).contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("分组操作")
                } else if isCollapsed && group.bucket != .done {
                    StatusDot(bucket: group.bucket)
                }
            }
            .foregroundStyle(Theme.muted)
            .frame(minHeight: 24)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(hovered ? Theme.selection.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 4)
            .padding(.top, 8)
            .contentShape(Rectangle())
        }
        .onTapGesture {
            withAnimation(.snappy(duration: 0.2)) {
                model.toggleGroupCollapsed(group.id)
            }
        }
        .contextMenu { groupMenu(group, all: all, auto: auto, content: content) }
        .modifier(SidebarReorder(enabled: canReorder(group), payload: Self.projectPayload(group.id), target: group.id, dropTarget: $dropTarget) { items in
            guard let id = items.compactMap(Self.parseProjectPayload).first else { return false }
            withAnimation(.snappy(duration: 0.2)) { model.moveProject(id, to: group.id) }
            return true
        })
    }

    @ViewBuilder private func groupRows(_ group: SessionGroup, auto: [String: String], kids: [String: [Agent]],
                                        activities: [String: SessionActivity], shortcuts: [String: Int],
                                        newSessionTargets: @autoclosure () -> [SessionTarget], isCollapsed: Bool) -> some View {
        if !isCollapsed, group.rows.isEmpty, case .project = group.kind {
            let targets = newSessionTargets()
            if targets.count > 1 {
                Menu {
                    ForEach(targets, id: \.host.id) { target in
                        Button(target.host.label) { start(target) }
                    }
                } label: {
                    newWorkspaceLabel
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            } else if let target = targets.first {
                Button { start(target) } label: { newWorkspaceLabel }
                    .buttonStyle(.plain)
            }
        }

        // A collapsed group still shows the session being viewed, so the selection never disappears (official 0.15 #8395).
        let showAll = expandedAll.contains(group.id) || !model.search.isEmpty
        let visible = isCollapsed ? group.rows.filter { isSelected($0.serverId, $0.agent) }
            : showAll ? group.rows : Array(group.rows.prefix(Self.rowsPerGroup))
        let rows = visible.map {
            SidebarWorkspaceRow(id: AppModel.rowKey(serverId: $0.serverId, agent: $0.agent),
                                serverId: $0.serverId, agent: $0.agent, bucket: $0.bucket)
        }
        ForEach(rows) { row in
            // Search can reveal many children. Keep them in the outer lazy stack.
            Group {
                let ref = AgentRef(serverId: row.serverId, agentId: row.agent.id)
                let workspace = row.agent.workspaceId.flatMap { model.workspace(WorkspaceRef(serverId: row.serverId, workspaceId: $0)) }
                // 单会话直接进入；多个会话才提供展开入口。
                let children = row.agent.workspaceId.flatMap { kids[row.serverId + "|" + $0] } ?? []
                let expandKey = row.id
                let childrenOpen = children.count > 1 && (!model.search.isEmpty || model.expandedSessionRows.contains(expandKey))
                // Collapsed, the second line sums the workspace's sessions; expanded, each session row carries its own.
                let sessions = children.count > 1 ? children : [row.agent]
                SessionRow(agent: row.agent, bucket: row.bucket, selected: isSelected(row.serverId, row.agent), workspace: workspace,
                           context: rowContext(group, row.agent, serverId: row.serverId),
                           shortcut: shortcuts["row:" + row.id],
                           childCount: children.count > 1 ? children.count : 0, expanded: childrenOpen,
                           onToggle: { toggleChildren(expandKey) },
                           serverId: row.serverId,
                           activity: childrenOpen ? nil : activity(of: sessions, serverId: row.serverId, in: activities),
                           activitySessionIds: sessions.map(\.id)) {
                    model.activateSidebar(ref, id: "row:" + row.id, child: false)
                }
                .navRow(.sidebar, id: "row:" + row.id, cornerRadius: 10)
                .contextMenu { rowMenu(row.agent, serverId: row.serverId, workspace: workspace) }
                .modifier(SidebarReorder(enabled: canReorder(group), payload: Self.rowPayload(group.id, expandKey),
                                         target: expandKey, dropTarget: $dropTarget) { items in
                    guard let (gid, key) = items.compactMap(Self.parseRowPayload).first, gid == group.id else { return false }
                    withAnimation(.snappy(duration: 0.2)) { model.moveWorkspace(key, to: expandKey, inGroup: group.id) }
                    return true
                })
                #if os(iOS)
                .modifier(SwipeActions(
                    leading: row.bucket == .attention
                        ? SwipeAction(title: String(localized: "已读", bundle: AppBuild.resources), systemImage: "checkmark", tint: Theme.dotSuccess) {
                            if let workspace, let h = model.host(row.serverId) { Task { try? await h.markWorkspaceRead(workspace.id) } }
                            else { model.host(row.serverId)?.clearAttention(row.agent.id) }
                        }
                        : nil,
                    trailing: SwipeAction(title: String(localized: "归档", bundle: AppBuild.resources), systemImage: "archivebox", tint: Theme.destructive) {
                        archiveFromSwipe(ref, workspace: workspace)
                    }))
                #endif
                if childrenOpen {
                    sessionRows(children, serverId: row.serverId, activities: activities, shortcuts: shortcuts)
                }
            }
        }
        if !isCollapsed && !showAll && group.rows.count > Self.rowsPerGroup {
            Button("显示其余 \(group.rows.count - Self.rowsPerGroup) 个") {
                withAnimation(.snappy(duration: 0.2)) { _ = expandedAll.insert(group.id) }
            }
            .buttonStyle(.plain)
            .font(.ui(size: 12))
            .foregroundStyle(Theme.muted)
            .padding(.leading, 40)
            .padding(.vertical, 6)
        }
    }

    private func workshopRow(_ row: SessionGroup.Row, key: String, label: String?,
                             activities: [String: SessionActivity], shortcuts: [String: Int]) -> some View {
        let ref = row.ref
        return SessionRow(agent: row.agent, bucket: row.bucket, selected: model.destination == .agent(ref),
                          context: label != nil && label != row.agent.displayTitle ? row.agent.displayTitle : nil,
                          shortcut: shortcuts["row:" + key], useAgentTitle: true, seatLabel: label,
                          serverId: row.serverId, activity: activities[row.serverId + "|" + row.agent.id],
                          activitySessionIds: [row.agent.id]) {
            model.activateSidebar(ref, id: "row:" + key, child: false)
        }
        .navRow(.sidebar, id: "row:" + key, cornerRadius: 10)
        .contextMenu { rowMenu(row.agent, serverId: row.serverId, workspace: nil) }
        #if os(iOS)
        .modifier(SwipeActions(
            leading: row.bucket == .attention
                ? SwipeAction(title: String(localized: "已读", bundle: AppBuild.resources), systemImage: "checkmark", tint: Theme.dotSuccess) {
                    model.host(row.serverId)?.clearAttention(row.agent.id)
                } : nil,
            trailing: SwipeAction(title: String(localized: "归档", bundle: AppBuild.resources), systemImage: "archivebox", tint: Theme.destructive) {
                archiveFromSwipe(ref, workspace: nil)
            }))
        #endif
    }

    private struct SidebarWorkspaceRow: Identifiable {
        let id: String
        let serverId: String
        let agent: Agent
        let bucket: StatusBucket
    }

    /// 左滑归档：空闲会话、普通工作区直接归档并给「撤销」；运行中的会话、worktree 仍先确认。
    private func archiveFromSwipe(_ ref: AgentRef, workspace: Workspace?) {
        guard let host = model.host(ref.serverId) else { return }
        if let workspace {
            if AppModel.canArchiveWithoutConfirm(workspace, host: host) {
                Task { await model.archiveWorkspace(workspace, on: host) }
            } else {
                archivingWorkspace = workspace
            }
        } else if host.agent(ref.agentId)?.status == .running {
            archivingAgent = ref
        } else {
            archiveAgent(ref, on: host)
        }
    }

    /// The second line of a row whose sessions these are; nil when there is nothing under them.
    private func activity(of sessions: [Agent], serverId: String, in index: [String: SessionActivity]) -> SessionActivity? {
        let parts = sessions.compactMap { index[serverId + "|" + $0.id] }
        return parts.isEmpty ? nil : SessionActivity.sum(parts)
    }

    private func archiveAgent(_ ref: AgentRef, on host: HostStore) {
        let title = host.agent(ref.agentId)?.displayTitle ?? ""
        Task { if (try? await host.archive(ref.agentId)) != nil { model.offerUndoArchive(ref, title: title, open: false) } }
    }

    private func toggleChildren(_ key: String) {
        withAnimation(.snappy(duration: 0.2)) {
            if model.expandedSessionRows.contains(key) { model.expandedSessionRows.remove(key) } else { model.expandedSessionRows.insert(key) }
        }
    }

    /// 展开后的工作区子会话行：缩进一级，点一下切到那个会话的标签页。只有这一层。
    private func sessionRows(_ sessions: [Agent], serverId: String, activities: [String: SessionActivity], shortcuts: [String: Int]) -> some View {
        ForEach(sessions, id: \.id) { session in
            let ref = AgentRef(serverId: serverId, agentId: session.id)
            // 不传工作区：改动数、分支、标题都是工作区的，和上面那行重复；子会话行只显示会话自己的标题和状态
            SessionRow(agent: session, bucket: session.bucket,
                       selected: model.destination == .agent(ref), shortcut: shortcuts["child:" + serverId + "|" + session.id],
                       useAgentTitle: true, depth: 1,
                       serverId: serverId, activity: activities[serverId + "|" + session.id],
                       activitySessionIds: [session.id]) {
                model.activateSidebar(ref, id: "child:" + serverId + "|" + session.id, child: true)
            }
            .navRow(.sidebar, id: "child:" + serverId + "|" + session.id, cornerRadius: 10)
            .contextMenu { rowMenu(session, serverId: serverId, workspace: nil) }
        }
    }

    /// Project group header: new session (per machine when the project is on several), new worktree, copy path, collapse.
    /// `all`、`auto` 是本次 body 已算好的分组列表和自动合并表：菜单内容随 body 一起构建，每个分组都现算会让侧栏重建时重算 N 遍。
    @ViewBuilder private func groupMenu(_ group: SessionGroup, all: [SessionGroup], auto: [String: String],
                                        content: SidebarContent) -> some View {
        if case .project = group.kind {
            let targets = sessionTargets(group, in: content)
            if targets.count > 1 {
                Menu("新建工作区", systemImage: "folder.badge.plus") {
                    ForEach(targets, id: \.host.id) { t in Button(t.host.label) { start(t) } }
                }
            } else if let t = targets.first {
                Button("新建工作区", systemImage: "folder.badge.plus") { start(t) }
            }
            if let w = group.workspace {
                let ref = WorkspaceRef(serverId: group.serverId, workspaceId: w.id)
                Button("新建 worktree 会话…", systemImage: "arrow.triangle.branch") { model.draftWorkspace = ref; model.destination = .newChat }
                Button("复制项目路径", systemImage: "doc.on.doc") { Pasteboard.copy(w.projectRootPath.isEmpty ? w.directory : w.projectRootPath) }
            } else if let project = group.project {
                Button("复制项目路径", systemImage: "doc.on.doc") { Pasteboard.copy(project.rootPath) }
            }
            if !targets.isEmpty { Divider() }
            // Name and icon live on each machine's own project.
            let editable: [ProjectEditTarget] = (content.editableProjects[group.id] ?? []).compactMap { e in
                model.host(e.serverId).map { ProjectEditTarget(host: $0, project: e.project) }
            }
            if editable.count > 1 {
                Menu("编辑项目", systemImage: "pencil") {
                    ForEach(editable) { t in Button(String(localized: "\(t.host.label) 上的「\(t.project.displayName)」…", bundle: AppBuild.resources)) { editingProject = t } }
                }
            } else if let t = editable.first {
                Button("编辑项目…", systemImage: "pencil") { editingProject = t }
            }
            // Same project under different names on different machines: merge by hand (kept in this app only).
            let others = all.filter { g in
                if case .project = g.kind { return g.id != group.id } else { return false }
            }
            if !others.isEmpty {
                Menu("合并到…", systemImage: "arrow.triangle.merge") {
                    Section("把「\(group.name)」并入") {
                        ForEach(others) { g in
                            Button(g.hostLabel.isEmpty ? g.name : g.name + " · " + g.hostLabel) { model.mergeProject(group.name, into: g.name) }
                        }
                    }
                }
            }
            if model.projectAliases.values.contains(group.name) {
                Button("取消合并", systemImage: "arrow.triangle.branch") { model.unmergeProject(group.name) }
            }
            #if os(macOS)
            // Hiding keeps the project and everything in it; the Projects menus and the filter line bring it back.
            Divider()
            Button("Hide project", systemImage: "eye.slash") {
                SidebarCommand.hideProject(group.id).run(model, sheets: .none)
            }
            Button("Show only this project", systemImage: "eye") {
                SidebarCommand.showOnlyProject(group.id).run(model, sheets: .none)
            }
            #endif
            if !editable.isEmpty {
                Divider()
                Button("从 Paseo 移除项目…", systemImage: "folder.badge.minus", role: .destructive) {
                    removingProject = (group.name, editable)
                }
            }
            Divider()
        }
        Button(model.collapsedGroups.contains(group.id) ? "展开" : "折叠") { model.toggleGroupCollapsed(group.id) }
        Button("全部折叠") { model.setCollapsedGroups(Set(all.map(\.id))) }
        Button("全部展开") { model.setCollapsedGroups([]) }
    }

    private var newWorkspaceLabel: some View {
        Label("新建工作区", systemImage: "plus")
            .font(.ui(size: Theme.base)).foregroundStyle(Theme.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            #if os(iOS)
            .frame(minHeight: 44)
            #else
            .frame(minHeight: 34)
            #endif
            .padding(.leading, 40).padding(.trailing, 16)
            .contentShape(Rectangle())
    }

    /// Where a project group can start a session, one per machine: that machine's most recent workspace of the group,
    /// else its project of the same name (a workspace is opened in its main directory). The group's own machine first.
    private struct SessionTarget {
        let host: HostStore
        let workspace: Workspace?
        let project: Project?
    }

    /// Looks up the group's targets in the derived content; a machine that has gone is left out.
    private func sessionTargets(_ group: SessionGroup, in content: SidebarContent) -> [SessionTarget] {
        (content.newSessionTargets[group.id] ?? []).compactMap { t in
            model.host(t.serverId).map { SessionTarget(host: $0, workspace: t.workspace, project: t.project) }
        }
    }

    /// 「+」 on a project: a new workspace with its first session (official new-workspace screen). Adding a session to an
    /// existing workspace is the 「+」 in that workspace's tab bar.
    private func start(_ t: SessionTarget) {
        if let w = t.workspace {
            model.draftWorkspace = WorkspaceRef(serverId: t.host.id, workspaceId: w.id)
            model.destination = .newChat
        } else if let project = t.project {
            Task {
                do { try await model.startSession(in: project, host: t.host) } catch { sessionError = "\(error)" }
            }
        }
    }

    @ViewBuilder private func groupIcon(_ group: SessionGroup) -> some View {
        switch group.kind {
        case .project:
            if let host = model.host(group.serverId) { ProjectIcon(host: host, name: group.name, workspace: group.workspace, size: 16, project: group.project) }
        case .pinned: Image(systemName: "pin").font(.ui(size: 12)).foregroundStyle(Theme.muted)
        case .status(let b):
            if b == .done { Image(systemName: "checkmark.circle").font(.ui(size: 12)).foregroundStyle(Theme.muted) }
            else { StatusDot(bucket: b) }
        }
    }

    /// A workspace row is selected while any of its tabs is shown; a session without a workspace while it is shown.
    private func isSelected(_ serverId: String, _ agent: Agent) -> Bool {
        if let ws = agent.workspaceId { return model.currentWorkspace == WorkspaceRef(serverId: serverId, workspaceId: ws) }
        return model.destination == .agent(AgentRef(serverId: serverId, agentId: agent.id))
    }

    /// Project name under the title where the group does not already say it.
    private func rowContext(_ group: SessionGroup, _ agent: Agent, serverId: String) -> String? {
        if case .project = group.kind {
            // 合并进来的项目（worktree / 别的名字）标出自己的项目名，跨机器合并的再标出在哪台机器
            let multiHost = Set(group.rows.map(\.serverId)).count > 1
            let own = model.host(serverId).map { model.projectName(of: agent, in: $0) }.flatMap { $0 == group.name ? nil : $0 }
            let host = multiHost ? model.host(serverId)?.label : nil
            let parts = [own, host].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
        guard let h = model.host(serverId) else { return nil }
        return model.projectName(of: agent, in: h) + (model.hosts.count > 1 ? " · " + h.label : "")
    }

    @ViewBuilder private func rowMenu(_ agent: Agent, serverId: String, workspace: Workspace?) -> some View {
        if let host = model.host(serverId) {
            let ref = AgentRef(serverId: serverId, agentId: agent.id)
            if let workspace {
                // The row is the workspace; its sessions are tabs, managed from the tab bar.
                Button("在此工作区新建会话", systemImage: "square.and.pencil") {
                    model.select(.draft(UUID().uuidString), in: WorkspaceRef(serverId: serverId, workspaceId: workspace.id))
                }
                WorkspaceMenuItems(host: host, workspace: workspace, renaming: $renamingWorkspace, archiving: $archivingWorkspace,
                                   labeling: $labelingWorkspace)
            } else {
                if agent.bucket == .attention {
                    Button("已读", systemImage: "checkmark") { host.clearAttention(agent.id) }
                }
                Button("重命名…", systemImage: "pencil") { newName = agent.displayTitle; renamingAgent = ref }
                Button("复制会话 ID", systemImage: "doc.on.doc") { Pasteboard.copy(agent.id) }
                Divider()
                Button("归档…", systemImage: "archivebox", role: .destructive) { archivingAgent = ref }
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("还没有机器").font(.ui(size: 14))
            Text("在电脑上运行 paseo daemon pair，把配对链接粘贴进来。").font(.ui(size: 12)).foregroundStyle(Theme.muted)
            Button("添加机器") { showAddHost = true }.compatibleGlassButtonStyle(prominent: true).tint(Theme.accent)
        }
        .padding(16)
    }

    // MARK: Bottom bar

    #if os(macOS)
    private var bottomBar: some View {
        HStack {
            Spacer()
            SidebarGearMenu(showSettings: $showSettings, showAddHost: $showAddHost)
        }
        .padding(.horizontal, 14)
        .bottomBarPlacement()
    }
    #else
    private var bottomBar: some View { buttons }
    #endif

    /// Footer actions as floating capsules (Liquid Glass on newer systems): add project / usage / machines on the left,
    /// help / settings on the right (same actions as the official footer, native look).
    private var buttons: some View {
        CompatibleGlassEffectContainer(spacing: 12) {
            HStack {
                HStack(spacing: 2) {
                    footerButton("folder.badge.plus", help: String(localized: "添加项目", bundle: AppBuild.resources)) { NotificationCenter.default.post(name: .addProject, object: nil) }
                    if !model.zeroSubHosts.isEmpty {
                        footerButton("gauge.with.dots.needle.50percent", help: String(localized: "用量", bundle: AppBuild.resources), selected: model.destination == .usage) {
                            model.openUsage()
                        }
                    }
                    machinesMenu
                }
                .padding(4)
                .compatibleGlassEffect(in: Capsule(), interactive: true)
                Spacer()
                HStack(spacing: 2) {
                    helpMenu
                    footerButton("gearshape", help: String(localized: "设置（⌘,）", bundle: AppBuild.resources)) { model.settingsTab = 0; showSettings = true }
                        .keyboardShortcut(",", modifiers: .command)
                }
                .padding(4)
                .compatibleGlassEffect(in: Capsule(), interactive: true)
            }
            .padding(.horizontal, 14)
            .bottomBarPlacement()
        }
    }

    private func footerButton(_ icon: String, help: String, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { footerIcon(icon, selected: selected) }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel(help)
    }

    private func footerIcon(_ icon: String, selected: Bool = false) -> some View {
        Image(systemName: icon)
            .font(.ui(size: 16, weight: .medium))
            .foregroundStyle(selected ? Theme.foreground : Theme.muted)
            .frame(width: 36, height: 36)
            .mobileTouchTarget()
            .background(selected ? Theme.selection.opacity(0.8) : .clear, in: Circle())
            .contentShape(Circle())
    }

    /// Machines: status of each, filter the sidebar to one, add or manage them.
    private var machinesMenu: some View {
        Menu {
            Section("机器") {
                ForEach(model.hosts) { h in
                    Button { model.hostFilter = model.hostFilter == h.id ? nil : h.id } label: {
                        Label(h.label + "　" + (h.latencyText ?? h.state.label), systemImage: model.hostFilter == h.id ? "checkmark" : h.state == .connected ? "circle.fill" : "circle")
                    }
                }
                if model.hostFilter != nil { Button("显示全部机器") { model.hostFilter = nil } }
            }
            Divider()
            Button("添加机器…", systemImage: "plus") { showAddHost = true }
            Button("管理机器…", systemImage: "server.rack") { model.settingsTab = 1; showSettings = true }
        } label: { footerIcon("server.rack", selected: model.hostFilter != nil) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("机器")
            .accessibilityLabel("机器")
    }

    private var helpMenu: some View {
        Menu {
            Button("键盘快捷键", systemImage: "keyboard") { NotificationCenter.default.post(name: .showShortcuts, object: nil) }
            Button("命令面板", systemImage: "command") { NotificationCenter.default.post(name: .openCommandPalette, object: nil) }
            Divider()
            Button("关于 / 版本信息", systemImage: "info.circle") { model.settingsTab = 0; showSettings = true }
            Link(destination: URL(string: "https://paseo.sh")!) { Label("Paseo 官网", systemImage: "safari") }
        } label: { footerIcon("questionmark.circle") }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("帮助")
            .accessibilityLabel("帮助")
    }
}

struct SearchCapsule: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
            TextField("搜索会话", text: $text).textFieldStyle(.plain)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.extraMuted) }.buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
            }
        }
        .font(.ui(size: 14))
        .padding(.horizontal, 14)
        .frame(height: 36)
        .compatibleGlassEffect(in: Capsule())
    }
}

struct SessionRow: View {
    let agent: Agent
    /// Most urgent status among the workspace's sessions.
    let bucket: StatusBucket
    let selected: Bool
    var workspace: Workspace? = nil
    /// Secondary line (project) when the group is not a project.
    var context: String? = nil
    var shortcut: Int? = nil
    /// 子会话行用会话自己的标题（不用工作区标题）
    var useAgentTitle = false
    var seatLabel: String? = nil
    /// 缩进层级：0 工作区行，1 工作区里的子会话
    var depth = 0
    /// 工作区里可展开的会话数，0 表示没有展开入口。
    var childCount = 0
    var expanded = false
    var onToggle: (() -> Void)? = nil
    /// Host of the row's sessions; the second line's lists are read there.
    var serverId = ""
    /// The second line: what runs underneath the row's sessions. Nil means the row has one line.
    var activity: SessionActivity? = nil
    /// The sessions the second line counts.
    var activitySessionIds: [String] = []
    let action: () -> Void

    private var pullRequest: PullRequestInfo? { workspace?.pullRequest }
    #if os(iOS)
    @Environment(\.swipeTapGuard) private var swipeTapGuard
    /// 左滑归档松手时，行按钮会把这次触摸当成点击直接进会话；刚滑过就不算点击。
    private func tapped() {
        if swipeTapGuard?.suppressesTap == true { return }
        action()
    }
    #else
    private func tapped() { action() }
    #endif
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// iPhone: the change counts and PR number go on a second line instead of cutting the title short.
    private var badgesBelow: Bool { sizeClass == .compact }
    #else
    private let badgesBelow = false
    #endif
    /// 工作区用自身名称，不复用从会话生成的摘要标题；子行才显示会话标题。
    var title: String {
        if let seatLabel { return seatLabel }
        guard !useAgentTitle, agent.workspaceId != nil else { return agent.displayTitle }
        if let name = workspace?.name, !name.isEmpty { return name }
        let directory = (workspace?.directory).flatMap { $0.isEmpty ? nil : $0 } ?? agent.cwd
        let name = (directory as NSString).lastPathComponent
        return name.isEmpty ? String(localized: "工作区", bundle: AppBuild.resources) : name
    }

    var body: some View {
        #if DEBUG
        let _ = SidebarLayoutCounters.rowCount += 1
        #endif
        Group {
            if let activity {
                VStack(alignment: .leading, spacing: 0) {
                    mainLine
                    SessionRowActivity(activity: activity, serverId: serverId, sessionIds: activitySessionIds,
                                       leading: titleInset, open: tapped)
                }
            } else {
                mainLine
            }
        }
        #if os(iOS)
        .padding(.leading, CGFloat(depth) * 48)
        #else
        .padding(.leading, CGFloat(depth) * 16)
        #endif
        .background(selected ? Theme.selection : .clear, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 4)
        .help(hoverInfo)
    }

    /// Where the title starts: after the expand chevron or the leading inset, then the status mark.
    private var titleInset: CGFloat {
        #if os(iOS)
        let chevron: CGFloat = 44
        #else
        let chevron: CGFloat = 12
        #endif
        return (childCount > 0 ? chevron : 12) + 16 + 8
    }

    /// Line 1: the session's own status mark, title, badges and the expand controls.
    private var mainLine: some View {
        HStack(spacing: 0) {
            if childCount > 0 {
                Button { onToggle?() } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.ui(size: 10, weight: .semibold)).foregroundStyle(Theme.muted)
                        #if os(iOS)
                        .frame(width: 44, height: 44)
                        #else
                        .frame(width: 12, height: 34)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? String(localized: "收起会话列表", bundle: AppBuild.resources) : String(localized: "展开 \(childCount) 个会话", bundle: AppBuild.resources))
            }
            Button(action: tapped) {
                HStack(spacing: 8) {
                    // Status sits in front of the title, in the indent under the project icon.
                    StatusDot(bucket: bucket).frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            // One step above the official base size (users found the list small).
                            .font(.ui(size: Theme.base + 1, weight: selected ? .semibold : .regular))
                            .foregroundStyle(Theme.foreground)
                            .lineLimit(1)
                        if let context {
                            Text(context).font(.ui(size: Theme.base - 2)).foregroundStyle(Theme.extraMuted).lineLimit(1)
                        }
                        if badgesBelow, hasBadges { HStack(spacing: 8) { badges } }
                    }
                    Spacer(minLength: 6)
                    if let shortcut {
                        Text("⌘\(shortcut)").font(.ui(size: 11, weight: .medium))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(Theme.muted)
                    }
                    if let wt = workspace, wt.kind == "worktree" {
                        // 在 worktree 里跑的会话：小树图标，悬停看分支
                        Image(systemName: "tree").font(.ui(size: Theme.base - 2)).foregroundStyle(Theme.muted)
                            .help(String(localized: "worktree · 分支 \(wt.currentBranch ?? "—")", bundle: AppBuild.resources) + "\n" + wt.directory)
                    }
                    if !badgesBelow { badges }
                    trailing
                }
                .padding(.leading, childCount > 0 ? 0 : 12)
                .padding(.trailing, 12)
                // Touch: the system's 44pt row (34 was the Mac size, cramped and fiddly to hit on a phone).
                #if os(iOS)
                .frame(minHeight: 44)
                #else
                .frame(minHeight: 34)
                #endif
                .padding(.vertical, context == nil && !(badgesBelow && hasBadges) ? 0 : 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if childCount > 1 {
                Button { onToggle?() } label: {
                    Text(verbatim: "\(childCount)")
                        .font(.ui(size: Theme.base - 2.5))
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Theme.surface2, in: Capsule())
                        #if os(iOS)
                        .frame(width: 44, height: 44)
                        #else
                        .frame(width: 28, height: 34)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? String(localized: "收起会话列表", bundle: AppBuild.resources) : String(localized: "展开 \(childCount) 个会话", bundle: AppBuild.resources))
            }
        }
    }

    private var hasBadges: Bool {
        pullRequest.map { $0.number != nil && ($0.isOpen || $0.isMerged) } ?? false
    }

    /// The open / merged PR number.
    @ViewBuilder private var badges: some View {
        if let pr = pullRequest, let n = pr.number, pr.isOpen || pr.isMerged {
            HStack(spacing: 3) {
                if pr.isOpen, pr.checksStatus != nil, pr.checksStatus != "none" { ChecksDot(status: pr.checksStatus) }
                Text("#\(n)").font(.ui(size: Theme.base - 2))
            }
            .foregroundStyle(pr.isMerged ? SwiftUI.Color.purple : Theme.muted)
            .help(pr.title)
        }
    }

    /// Official hover card, as a tooltip: title, path, branch, PR and checks.
    private var hoverInfo: String {
        var lines = [title, agent.cwd]
        if let b = workspace?.currentBranch { lines.append(String(localized: "分支 \(b)", bundle: AppBuild.resources)) }
        if let pr = workspace?.pullRequest {
            lines.append("PR " + (pr.number.map { "#\($0) " } ?? "") + pr.title)
            if !pr.checks.isEmpty {
                let failed = pr.checks.filter { $0.status == "failure" }.count, pending = pr.checks.filter { $0.status == "pending" }.count
                lines.append(String(localized: "检查：", bundle: AppBuild.resources) + (failed > 0 ? String(localized: "\(failed) 项失败", bundle: AppBuild.resources) : pending > 0 ? String(localized: "\(pending) 项进行中", bundle: AppBuild.resources) : String(localized: "全部通过", bundle: AppBuild.resources)))
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Right side: only how long a running session has been quiet; the status itself is in front.
    @ViewBuilder private var trailing: some View {
        if agent.bucket == .running {
            // Re-evaluated every minute: a running session that stopped reporting may be stuck.
            TimelineView(.everyMinute) { context in
                if let quiet = agent.quietMinutes(now: context.date) {
                    Text("\(quiet) 分钟").font(.ui(size: 10.5)).foregroundStyle(Theme.dotWarning)
                        .help("运行中，但已经 \(quiet) 分钟没有新动静")
                }
            }
        }
    }
}

#if os(iOS)
struct SwipeAction {
    let title: String
    let systemImage: String
    let tint: Color
    let action: () -> Void
}

/// iPhone list swipes on the hand-drawn sidebar rows (List's swipeActions need a List):
/// drag to reveal the button, drag far to trigger it.
/// 横滑进行中或刚结束时，行里的按钮不响应松手点击（引用类型：按钮松手时同步读取，不等视图刷新）。
/// 只看最近一次横滑的时间，不靠「滑动中」标记：手势被系统取消时 onEnded 可能不来，标记会卡住让整行再也点不进去。
final class SwipeTapGuard: @unchecked Sendable { // 只在主线程手势回调里读写
    var swiping = false
    var lastSwipeAt: Date?
    var suppressesTap: Bool { lastSwipeAt.map { Date().timeIntervalSince($0) < 0.5 } == true }
}

private struct SwipeTapGuardKey: EnvironmentKey {
    static let defaultValue: SwipeTapGuard? = nil
}

extension EnvironmentValues {
    var swipeTapGuard: SwipeTapGuard? {
        get { self[SwipeTapGuardKey.self] }
        set { self[SwipeTapGuardKey.self] = newValue }
    }
}

private struct AnyLabelStyle: LabelStyle {
    private let make: (Configuration) -> AnyView
    init<S: LabelStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

struct SwipeActions: ViewModifier {
    let leading: SwipeAction?
    let trailing: SwipeAction?
    @State private var tapGuard = SwipeTapGuard()
    @State private var offset: CGFloat = 0
    @State private var settled: CGFloat = 0
    /// 拖过了触发位置，松手即执行。
    @State private var armed = false
    private let reveal: CGFloat = 76
    private let trigger: CGFloat = 170

    func body(content: Content) -> some View {
        content
            .environment(\.swipeTapGuard, tapGuard)
            // While open, a tap on the row closes it instead of opening the session. Only on the row itself
            // (it moves with it): covering the revealed button too swallowed its tap, so 归档 did nothing.
            .overlay { if settled != 0 { Color.clear.contentShape(Rectangle()).onTapGesture { close() } } }
            .offset(x: offset)
            .background(alignment: offset > 0 ? .leading : .trailing) {
                if let a = offset > 0 ? leading : offset < 0 ? trailing : nil {
                    Button {
                        close()
                        a.action()
                    } label: {
                        // 越过触发位置：图标旁出现文字、整块加深，松手就会执行。
                        Label(a.title, systemImage: a.systemImage)
                            .labelStyle(armed ? AnyLabelStyle(.titleAndIcon) : AnyLabelStyle(.iconOnly))
                            .font(.ui(size: armed ? 15 : 16, weight: .semibold)).foregroundStyle(.white)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: armed ? (offset < 0 ? .leading : .trailing) : .center)
                            .padding(.horizontal, armed ? 16 : 0)
                            .background(a.tint.opacity(armed ? 1 : 0.85), in: RoundedRectangle(cornerRadius: 10))
                            .animation(.snappy(duration: 0.15), value: armed)
                    }
                    .buttonStyle(.plain)
                    .frame(width: abs(offset))
                    .padding(.horizontal, 4)
                    .accessibilityLabel(a.title)
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 20)
                    .onChanged { v in
                        guard abs(v.translation.width) > abs(v.translation.height) * 1.5 else { return }
                        tapGuard.swiping = true
                        tapGuard.lastSwipeAt = Date()
                        var x = settled + v.translation.width
                        if x > 0, leading == nil { x = 0 }
                        if x < 0, trailing == nil { x = 0 }
                        offset = x
                        let nowArmed = abs(x) >= trigger
                        if nowArmed != armed {
                            armed = nowArmed
                            UISelectionFeedbackGenerator().selectionChanged()
                        }
                    }
                    .onEnded { _ in
                        armed = false
                        if tapGuard.swiping { tapGuard.swiping = false; tapGuard.lastSwipeAt = Date() }
                        let x = offset
                        if x <= -trigger, let t = trailing { close(); fire(t) }
                        else if x >= trigger, let l = leading { close(); fire(l) }
                        else {
                            let target: CGFloat = x < -reveal / 2 ? -reveal : x > reveal / 2 ? reveal : 0
                            withAnimation(.snappy(duration: 0.2)) { offset = target }
                            settled = target
                        }
                    }
            )
            .accessibilityActions {
                if let l = leading { Button(l.title, action: l.action) }
                if let t = trailing { Button(t.title, action: t.action) }
            }
            #if DEBUG
            // PASEO_SWIPE_DEMO=1: the first row starts swiped open (screenshots).
            .onAppear {
                if ProcessInfo.processInfo.environment["PASEO_SWIPE_DEMO"] == "1", !Self.demoShown, trailing != nil {
                    Self.demoShown = true
                    offset = -reveal; settled = -reveal
                }
            }
            #endif
    }

    #if DEBUG
    @MainActor private static var demoShown = false
    #endif

    private func close() {
        withAnimation(.snappy(duration: 0.2)) { offset = 0 }
        settled = 0
    }

    private func fire(_ a: SwipeAction) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        a.action()
    }
}
#endif

extension Agent {
    /// Running sessions with no update for this long are flagged (sidebar, menu bar).
    static let quietThreshold: TimeInterval = 10 * 60

    /// Minutes since the last update of a running session, once past the threshold.
    func quietMinutes(now: Date = Date()) -> Int? {
        guard status == .running, let t = updatedAt, now.timeIntervalSince(t) > Self.quietThreshold else { return nil }
        return Int(now.timeIntervalSince(t) / 60)
    }
}

enum Pasteboard {
    static func copy(_ s: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #else
        UIPasteboard.general.string = s
        #endif
    }
}

/// A project's icon (its own image, from the daemon) or, like the official app, its initial on a muted
/// identity colour picked by hashing the project key.
struct ProjectIcon: View {
    let host: HostStore
    let name: String
    let workspace: Workspace?
    var size: CGFloat = 16
    /// For a project without workspaces: where its id, key and icon revision come from.
    var project: Project? = nil
    @Environment(\.displayScale) private var displayScale
    @State private var decodedImage: Image?

    private var projectId: String? { workspace?.projectId ?? project?.id }
    private var revision: String? { workspace?.projectIconRevision ?? project?.iconRevision }

    // Official styles/identity-colors.ts, same order (the hash indexes into it).
    private static let colors: [UInt32] = [0x7a6aa8, 0x3d7ea6, 0x388068, 0xa4673a, 0xb05c80, 0x6a70b8, 0x368080, 0xb06260, 0x8f7838, 0x5179b0]

    /// Official createProjectViewKey: the project key, else JSON [serverId, projectId].
    private var viewKey: String {
        if let k = workspace?.projectKey ?? project?.projectKey, !k.isEmpty { return k }
        return "[\"\(host.id)\",\"\(projectId ?? name)\"]"
    }

    private var color: Color {
        var hash: UInt32 = 0
        for unit in viewKey.utf16 { hash = hash &* 31 &+ UInt32(unit) }
        let rgb = Self.colors[Int(hash % UInt32(Self.colors.count))]
        return Color(red: Double(rgb >> 16 & 0xff) / 255, green: Double(rgb >> 8 & 0xff) / 255, blue: Double(rgb & 0xff) / 255)
    }

    private struct ImageRequest: Equatable {
        let data: Data?
        let pixels: Int
    }

    var body: some View {
        let request = ImageRequest(data: projectId.flatMap { host.projectIcons[$0]?.data }, pixels: max(1, Int((size * displayScale).rounded(.up))))
        Group {
            if let image = decodedImage {
                // Someone's logo: sized, never clipped (official project-icon-view.tsx).
                image.resizable().scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: (size * 0.25).rounded())
                    .fill(color)
                    .overlay {
                        Text(String(name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "?"))
                            .font(.ui(size: size * 0.62, weight: .semibold))
                            .foregroundStyle(.white)
                    }
            }
        }
        .frame(width: size, height: size)
        .task(id: (projectId ?? "") + (revision ?? "")) {
            if let projectId { await host.loadProjectIcon(projectId: projectId, revision: revision) }
        }
        .task(id: request) {
            guard let data = request.data else { decodedImage = nil; return }
            let image = await ProjectIconDecoder.shared.decode(data, maxPixel: request.pixels)
            guard !Task.isCancelled else { return }
            if let image { decodedImage = Image(decorative: image, scale: displayScale) }
            else {
                // 保留平台原有格式支持（例如 Mac 能解码而 ImageIO 不支持的图标），也只在数据变化时执行一次。
                #if os(macOS)
                decodedImage = NSImage(data: data).map { Image(nsImage: $0) }
                #else
                decodedImage = UIImage(data: data).map { Image(uiImage: $0) }
                #endif
            }
        }
    }
}

/// 图标只在数据或显示尺寸改变时解码；滚动和悬停不重复解码原图。
actor ProjectIconDecoder {
    static let shared = ProjectIconDecoder()
    func decode(_ data: Data, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary)
    }
}

/// 自己持有悬停状态的容器：悬停变化只重算这一块，不牵动外层视图。
private struct HoverReader<Content: View>: View {
    var forced = false
    @ViewBuilder let content: (Bool) -> Content
    @State private var hovered = false
    /// A menu opened from this block (its 「⋯」, 「+」 or context menu) keeps it in its hover state until it closes,
    /// so the button the menu came from stays drawn under the menu.
    /// Counts the menus and submenus open from here: a submenu closing leaves its parent open.
    @State private var openMenus = 0

    var body: some View {
        content(hovered || openMenus > 0 || forced)
            .onHover { on in
                hovered = on
            }
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                if hovered || openMenus > 0 { openMenus += 1 }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
                if openMenus > 0 { openMenus -= 1 }
            }
            #endif
    }
}

/// 侧栏拖动排序：可以拖起来，也可以接住别的项；鼠标停在上面时在顶部画一条插入提示线。
private struct SidebarReorder: ViewModifier {
    let enabled: Bool
    let payload: String
    let target: String
    @Binding var dropTarget: String?
    let onDrop: ([String]) -> Bool

    func body(content: Content) -> some View {
        if enabled {
            content
                .draggable(payload)
                .dropDestination(for: String.self) { items, _ in
                    dropTarget = nil
                    return onDrop(items)
                } isTargeted: { on in
                    if on { dropTarget = target } else if dropTarget == target { dropTarget = nil }
                }
                .overlay(alignment: .top) {
                    if dropTarget == target {
                        Capsule().fill(Theme.accent).frame(height: 2).padding(.horizontal, 10)
                    }
                }
        } else {
            content
        }
    }
}
