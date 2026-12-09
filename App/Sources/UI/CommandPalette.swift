// ⌘K command center: actions, sessions, workspaces, workspace and agent commands; ⌘P searches files.
// Official: command-center/ (sections, fuzzy match, nested pages).

import PaseoKit
import SwiftUI

struct CommandPalette: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Binding var showSettings: Bool
    /// Start in file search (⌘P).
    var filesMode = false
    @State private var query = ""
    @State private var index = 0
    @State private var page: Page?
    @State private var files: [HostStore.PathSuggestion] = []
    @FocusState private var focused: Bool

    struct Item: Identifiable {
        let id: String
        let section: String
        let title: String
        var subtitle: String = ""
        let systemImage: String
        var bucket: StatusBucket? = nil
        var date: Date = .distantPast
        var run: () -> Void = {}
        /// Opens a nested list instead of running.
        var page: (() -> Page)? = nil
    }

    struct Page {
        let title: String
        let items: [Item]
    }

    private var workspaceRef: WorkspaceRef? { model.currentWorkspace }
    private var host: HostStore? { workspaceRef.flatMap { model.host($0.serverId) } }
    private var workspace: Workspace? { workspaceRef.flatMap { model.workspace($0) } }
    private var currentAgent: (HostStore, Agent)? {
        if case .agent(let r) = model.destination, let h = model.host(r.serverId), let a = h.agent(r.agentId) { return (h, a) }
        return nil
    }

    // MARK: Items

    private var allItems: [Item] {
        if let page { return page.items }
        if filesMode { return fileItems }
        var out = globalActions + workspaceActions + agentActions
        for h in model.hosts {
            for a in h.agents.values where a.archivedAt == nil && !h.isNested(a) {
                // A named worker shows its run name over its plan line and what it was asked for.
                let worker = model.workerName(a)
                out.append(Item(id: "a" + h.id + a.id, section: String(localized: "会话", bundle: AppBuild.resources), title: worker?.title ?? a.displayTitle,
                                subtitle: worker?.detail ?? (model.projectName(of: a, in: h) + " · " + h.label), systemImage: "bubble.left",
                                bucket: a.bucket, date: a.lastUserMessageAt ?? a.updatedAt ?? .distantPast) {
                    model.open(AgentRef(serverId: h.id, agentId: a.id))
                })
            }
            for w in h.workspaces.values {
                out.append(Item(id: "w" + h.id + w.id, section: String(localized: "工作区", bundle: AppBuild.resources), title: w.name.isEmpty ? w.projectDisplayName : w.name,
                                subtitle: [w.projectDisplayName, w.currentBranch, h.label].compactMap { $0 }.joined(separator: " · "),
                                systemImage: w.pinnedAt != nil ? "pin" : "folder", date: w.activityAt ?? .distantPast) {
                    let ref = WorkspaceRef(serverId: h.id, workspaceId: w.id)
                    if let t = model.selectedTab(ref) { model.select(t, in: ref) } else { model.select(.draft(UUID().uuidString), in: ref) }
                })
            }
        }
        return out
    }

    private var globalActions: [Item] {
        var items = [
            Item(id: "new", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "新聊天", bundle: AppBuild.resources), subtitle: "⌘N", systemImage: "square.and.pencil") { model.destination = .newChat },
            Item(id: "files", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "搜索文件…", bundle: AppBuild.resources), subtitle: "⌘P", systemImage: "doc.text.magnifyingglass",
                 page: { Page(title: String(localized: "搜索文件", bundle: AppBuild.resources), items: []) }),
            Item(id: "addProject", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "添加项目…", bundle: AppBuild.resources), systemImage: "folder.badge.plus") { post(.addProject) },
            Item(id: "import", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "导入外部会话…", bundle: AppBuild.resources), systemImage: "square.and.arrow.down") { post(.importSessions) },
            Item(id: "history", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "会话历史", bundle: AppBuild.resources), subtitle: "⌘Y", systemImage: "clock.arrow.circlepath") { model.destination = .history },
            Item(id: "projects", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "项目", bundle: AppBuild.resources), subtitle: "⌥⌘P", systemImage: "folder") { model.destination = .projects },
            Item(id: "schedules", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "计划任务", bundle: AppBuild.resources), systemImage: "calendar") { model.destination = .schedules },
            Item(id: "settings", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "设置", bundle: AppBuild.resources), subtitle: "⌘,", systemImage: "gearshape") { showSettings = true },
            Item(id: "sidebar", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "显示/隐藏侧栏", bundle: AppBuild.resources), subtitle: "⌘B", systemImage: "sidebar.left") { post(.toggleSidebar) },
            Item(id: "theme", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "切换主题", bundle: AppBuild.resources), subtitle: "⌥⌘T", systemImage: "circle.lefthalf.filled") { post(.cycleAppearance) },
            Item(id: "keys", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "键盘快捷键", bundle: AppBuild.resources), subtitle: "⌘/", systemImage: "keyboard") { post(.showShortcuts) },
            Item(id: "groupProject", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "侧栏按项目分组", bundle: AppBuild.resources), systemImage: "folder") { model.grouping = .project },
            Item(id: "groupStatus", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "侧栏按状态分组", bundle: AppBuild.resources), systemImage: "circle.grid.2x1") { model.grouping = .status },
        ]
        if !model.zeroSubHosts.isEmpty {
            items.append(Item(id: "usage", section: String(localized: "操作", bundle: AppBuild.resources), title: String(localized: "用量", bundle: AppBuild.resources),
                              systemImage: "chart.bar") { model.openUsage() })
        }
        return items
    }

    private var workspaceActions: [Item] {
        guard let ref = workspaceRef, let host, let w = workspace else { return [] }
        let tab: (WorkspaceTabCommand) -> Void = { c in NotificationCenter.default.post(name: .workspaceTabCommand, object: c) }
        var out: [Item] = [
            Item(id: "wsAgent", section: String(localized: "当前工作区", bundle: AppBuild.resources), title: String(localized: "新会话标签", bundle: AppBuild.resources), subtitle: "⇧⌘A", systemImage: "square.and.pencil") { tab(.newAgent) },
            Item(id: "wsTerm", section: String(localized: "当前工作区", bundle: AppBuild.resources), title: String(localized: "新终端", bundle: AppBuild.resources), subtitle: "⇧⌘T", systemImage: "apple.terminal") { tab(.newTerminal) },
            Item(id: "wsChanges", section: String(localized: "当前工作区", bundle: AppBuild.resources), title: String(localized: "打开改动", bundle: AppBuild.resources), subtitle: "⇧⌘G", systemImage: "plusminus") { model.select(.changes, in: ref) },
            Item(id: "wsFiles", section: String(localized: "当前工作区", bundle: AppBuild.resources), title: String(localized: "打开文件", bundle: AppBuild.resources), subtitle: "⇧⌘E", systemImage: "folder") { model.select(.files, in: ref) },
            Item(id: "wsExplorer", section: String(localized: "当前工作区", bundle: AppBuild.resources), title: String(localized: "显示/隐藏右栏", bundle: AppBuild.resources), subtitle: "⌘E", systemImage: "sidebar.right") { tab(.toggleExplorer) },
            Item(id: "wsPin", section: String(localized: "当前工作区", bundle: AppBuild.resources), title: w.pinnedAt == nil ? String(localized: "置顶工作区", bundle: AppBuild.resources) : String(localized: "取消置顶工作区", bundle: AppBuild.resources), subtitle: "⇧⌘P", systemImage: "pin") {
                Task { try? await host.pinWorkspace(w.id, pinned: w.pinnedAt == nil) }
            },
            Item(id: "wsPath", section: String(localized: "当前工作区", bundle: AppBuild.resources), title: String(localized: "复制工作区路径", bundle: AppBuild.resources), systemImage: "doc.on.doc") { Pasteboard.copy(w.directory) },
        ]
        if let b = w.currentBranch {
            out.append(Item(id: "wsBranch", section: String(localized: "当前工作区", bundle: AppBuild.resources), title: String(localized: "复制分支名", bundle: AppBuild.resources), subtitle: b, systemImage: "arrow.triangle.branch") { Pasteboard.copy(b) })
        }
        if w.isGit {
            for (id, title, icon) in [("pull", String(localized: "Git：拉取", bundle: AppBuild.resources), "arrow.down"), ("push", String(localized: "Git：推送", bundle: AppBuild.resources), "arrow.up"), ("pullPush", String(localized: "Git：拉取后推送", bundle: AppBuild.resources), "arrow.up.arrow.down"),
                                      ("mergeFromBase", String(localized: "Git：从 base 合并", bundle: AppBuild.resources), "arrow.triangle.merge")] {
                out.append(Item(id: "git" + id, section: String(localized: "当前工作区", bundle: AppBuild.resources), title: title, systemImage: icon) {
                    Task { try? await host.gitAction(id, cwd: w.directory) }
                })
            }
            if let pr = w.pullRequest, let u = URL(string: pr.url) {
                out.append(Item(id: "prOpen", section: String(localized: "当前工作区", bundle: AppBuild.resources), title: String(localized: "在浏览器打开 PR", bundle: AppBuild.resources), subtitle: pr.number.map { "#\($0)" } ?? "", systemImage: "safari") {
                    openURL(u)
                })
            }
        }
        return out
    }

    @Environment(\.openURL) private var openURL

    private var agentActions: [Item] {
        guard let (host, a) = currentAgent else { return [] }
        var out: [Item] = []
        let models = host.providers.first { $0["provider"]?.stringValue == a.provider }?["models"]?.arrayValue ?? []
        if !models.isEmpty {
            out.append(Item(id: "agModel", section: String(localized: "当前会话", bundle: AppBuild.resources), title: String(localized: "切换模型…", bundle: AppBuild.resources), subtitle: ProviderName.withModel(a.model, provider: a.provider, entries: host.providers), systemImage: "sparkle", page: {
                let providerName = ProviderName.display(a.provider, entries: host.providers)
                return Page(title: String(localized: "切换模型", bundle: AppBuild.resources), items: models.map { m in
                    let id = m["id"]?.stringValue ?? ""
                    return Item(id: "m" + id, section: providerName, title: m["label"]?.stringValue ?? id, subtitle: id == a.model ? String(localized: "当前", bundle: AppBuild.resources) : "",
                                systemImage: id == a.model ? "checkmark" : "sparkle") { Task { try? await host.setModel(a.id, modelId: id) } }
                })
            }))
            let entry = models.first { $0["id"]?.stringValue == a.model } ?? models.first { $0["isDefault"]?.boolValue == true }
            let thinking = entry?["thinkingOptions"]?.arrayValue ?? []
            if !thinking.isEmpty {
                out.append(Item(id: "agThink", section: String(localized: "当前会话", bundle: AppBuild.resources), title: String(localized: "切换思考强度…", bundle: AppBuild.resources), systemImage: "brain", page: {
                    Page(title: String(localized: "思考强度", bundle: AppBuild.resources), items: thinking.map { o in
                        let id = o["id"]?.stringValue ?? ""
                        return Item(id: "t" + id, section: String(localized: "思考", bundle: AppBuild.resources), title: o["label"]?.stringValue ?? id, systemImage: "brain") {
                            Task { try? await host.setThinking(a.id, optionId: id) }
                        }
                    })
                }))
            }
        }
        if !a.availableModes.isEmpty {
            out.append(Item(id: "agMode", section: String(localized: "当前会话", bundle: AppBuild.resources), title: String(localized: "切换权限模式…", bundle: AppBuild.resources), subtitle: a.currentMode?.label ?? "", systemImage: "shield.lefthalf.filled", page: {
                Page(title: String(localized: "权限模式", bundle: AppBuild.resources), items: a.availableModes.map { m in
                    Item(id: "md" + m.id, section: String(localized: "模式", bundle: AppBuild.resources), title: m.label, subtitle: m.id == a.currentModeId ? String(localized: "当前", bundle: AppBuild.resources) : "",
                         systemImage: m.id == a.currentModeId ? "checkmark" : "shield") { Task { try? await host.setMode(a.id, modeId: m.id) } }
                })
            }))
        }
        for f in a.composerFeatures where f.isToggle {
            let on = f.boolValue
            out.append(Item(id: "ft" + f.id, section: String(localized: "当前会话", bundle: AppBuild.resources), title: on ? String(localized: "关闭 \(f.label)", bundle: AppBuild.resources) : String(localized: "打开 \(f.label)", bundle: AppBuild.resources), systemImage: "bolt") {
                Task { try? await host.setFeature(a.id, featureId: f.id, value: .bool(!on)) }
            })
        }
        out.append(Item(id: "agFind", section: String(localized: "当前会话", bundle: AppBuild.resources), title: String(localized: "在会话中查找", bundle: AppBuild.resources), subtitle: "⌘F", systemImage: "magnifyingglass") { post(.findInSession) })
        out.append(Item(id: "agOutline", section: String(localized: "当前会话", bundle: AppBuild.resources), title: String(localized: "提问大纲", bundle: AppBuild.resources), subtitle: "⇧⌘O", systemImage: "list.bullet.indent") { post(.showOutline) })
        out.append(Item(id: "agRename", section: String(localized: "当前会话", bundle: AppBuild.resources), title: String(localized: "重命名会话", bundle: AppBuild.resources), subtitle: "⇧⌘R", systemImage: "pencil") { post(.renameCurrent) })
        out.append(Item(id: "agId", section: String(localized: "当前会话", bundle: AppBuild.resources), title: String(localized: "复制会话 ID", bundle: AppBuild.resources), systemImage: "doc.on.doc") { Pasteboard.copy(a.id) })
        out.append(Item(id: "agArchive", section: String(localized: "当前会话", bundle: AppBuild.resources), title: String(localized: "归档会话", bundle: AppBuild.resources), subtitle: "⇧⌘⌫", systemImage: "archivebox") { post(.archiveCurrent) })
        return out
    }

    private var fileItems: [Item] {
        guard let ref = workspaceRef, let w = workspace else { return [] }
        return files.filter { !$0.isDirectory }.map { f in
            let abs = f.path.hasPrefix("/") ? f.path : w.directory + "/" + f.path
            let rel = abs.hasPrefix(w.directory + "/") ? String(abs.dropFirst(w.directory.count + 1)) : abs
            return Item(id: "f" + abs, section: String(localized: "文件", bundle: AppBuild.resources), title: (rel as NSString).lastPathComponent,
                        subtitle: (rel as NSString).deletingLastPathComponent, systemImage: "doc.text") {
                model.openFile(abs, line: nil, in: ref)
            }
        }
    }

    private var filtered: [Item] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let items = allItems
        if filesMode || page?.title == String(localized: "搜索文件", bundle: AppBuild.resources) { return Array(fileItems.prefix(60)) }
        guard !q.isEmpty else {
            // Recent sessions only when nothing is typed; workspaces and the long tail wait for a query.
            let recent = items.filter { $0.section == String(localized: "会话", bundle: AppBuild.resources) }.sorted { $0.date > $1.date }.prefix(6)
            return Array(recent) + agentActions + workspaceActions + globalActions
        }
        return items.compactMap { item -> (Item, Int)? in
            guard let s = Fuzzy.score(q, item.title + " " + item.subtitle) else { return nil }
            return (item, s)
        }
        .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.date > $1.0.date }
        .prefix(60).map(\.0)
    }

    private var searchingFiles: Bool { filesMode || page?.title == String(localized: "搜索文件", bundle: AppBuild.resources) }

    // MARK: View

    var body: some View {
        let list = filtered
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let page {
                    Button { self.page = nil; query = "" } label: {
                        Label(page.title, systemImage: "chevron.left").font(.ui(size: 12))
                            .padding(.horizontal, 8).frame(minHeight: 24).mobileTouchTarget().background(Theme.surface2, in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Image(systemName: searchingFiles ? "doc.text.magnifyingglass" : "magnifyingglass").foregroundStyle(Theme.muted)
                }
                TextField(searchingFiles ? (workspace == nil ? "先打开一个工作区" : "搜索「\(workspace?.name ?? "")」里的文件") : "搜索会话、工作区或操作",
                          text: $query)
                    .textFieldStyle(.plain)
                    .font(.ui(size: 17))
                    .focused($focused)
                    .onSubmit { run(list) }
                #if os(iOS)
                Button { dismiss() } label: { Image(systemName: "xmark").mobileTouchTarget() }
                    .accessibilityLabel("关闭")
                #endif
            }
            .padding(16)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, item in
                            if i == 0 || list[i - 1].section != item.section {
                                Text(item.section).font(.ui(size: 11, weight: .medium)).foregroundStyle(Theme.extraMuted)
                                    .padding(.horizontal, 12).padding(.top, i == 0 ? 2 : 10).padding(.bottom, 2)
                            }
                            Button { index = i; run(list) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: item.systemImage).frame(width: 20).foregroundStyle(Theme.muted)
                                    #if os(iOS)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title).lineLimit(2)
                                        if !item.subtitle.isEmpty {
                                            Text(item.subtitle).font(.ui(.caption)).foregroundStyle(Theme.muted).lineLimit(1)
                                        }
                                    }
                                    #else
                                    Text(item.title).lineLimit(1)
                                    #endif
                                    if let b = item.bucket, b != .done { StatusDot(bucket: b) }
                                    Spacer()
                                    #if os(macOS)
                                    Text(item.subtitle).font(.ui(size: 12)).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.head)
                                    #endif
                                    if item.page != nil { Image(systemName: "chevron.right").font(.ui(size: 10)).foregroundStyle(Theme.extraMuted) }
                                }
                                .padding(.horizontal, 12)
                                .frame(minHeight: 34)
                                .mobileTouchTarget()
                                .background(i == index ? Theme.surface2 : .clear, in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(i)
                        }
                        if list.isEmpty {
                            Text(searchingFiles && query.isEmpty ? "输入文件名" : "没有结果").foregroundStyle(Theme.muted)
                                .frame(maxWidth: .infinity).padding(.top, 40)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: index) { _, i in proxy.scrollTo(i) }
            }
        }
        .macOnly { $0.frame(width: 640, height: 480) }
        .onAppear {
            focused = true
            #if DEBUG
            if let q = ProcessInfo.processInfo.environment["PASEO_PALETTE_QUERY"] { query = q }
            #endif
        }
        .onChange(of: query) { index = 0 }
        .task(id: searchingFiles ? query : nil) {
            guard searchingFiles, let host, let w = workspace, !query.isEmpty else { files = []; return }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            files = await host.pathSuggestions(cwd: w.directory, query: query)
        }
        .onKeyPress(.downArrow) { index = min(index + 1, max(list.count - 1, 0)); return .handled }
        .onKeyPress(.upArrow) { index = max(index - 1, 0); return .handled }
        .onKeyPress(.escape) {
            if page != nil { page = nil; query = ""; return .handled }
            dismiss(); return .handled
        }
    }

    private func run(_ list: [Item]) {
        guard list.indices.contains(index) else { return }
        let item = list[index]
        if let p = item.page {
            page = p()
            query = ""
            index = 0
            return
        }
        dismiss()
        item.run()
    }

    private func post(_ name: Notification.Name) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            NotificationCenter.default.post(name: name, object: nil)
        }
    }
}

/// Subsequence match with bonuses for word starts and runs; nil when the query is not contained.
enum Fuzzy {
    static func score(_ query: String, _ text: String) -> Int? {
        let q = Array(query.lowercased()), t = Array(text.lowercased())
        guard !q.isEmpty else { return 0 }
        if let r = text.lowercased().range(of: query.lowercased()) {
            return 1000 - text.distance(from: text.startIndex, to: r.lowerBound)
        }
        var score = 0, qi = 0, last = -2
        for (ti, c) in t.enumerated() where qi < q.count && c == q[qi] {
            score += ti == last + 1 ? 8 : 1
            if ti == 0 || " /-_·.".contains(t[ti - 1]) { score += 6 }
            last = ti
            qi += 1
        }
        return qi == q.count ? score : nil
    }
}

/// ⌘/ — every shortcut, grouped and searchable. Official: keyboard-shortcuts help dialog.
struct ShortcutsHelpView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    /// The Go shortcuts; the inbox exists on the Mac only.
    private static let goTo: [(String, String)] = {
        var items = [("⌘Y", String(localized: "会话历史", bundle: AppBuild.resources)), ("⌥⌘P", String(localized: "项目", bundle: AppBuild.resources))]
        #if os(macOS)
        items.append(("⌘I", String(localized: "Inbox", bundle: AppBuild.resources)))
        #endif
        items += [("⌘1…9", String(localized: "第 N 个会话", bundle: AppBuild.resources)), ("⌘[ / ⌘]", String(localized: "上一个/下一个会话", bundle: AppBuild.resources))]
        return items
    }()

    /// The single keys that work outside text fields; the Mac only.
    private static let navigation: [(String, [(String, String)])] = {
        #if os(macOS)
        return [(String(localized: "Outside text fields", bundle: AppBuild.resources), [
            ("i", String(localized: "Open the Inbox's list, from a conversation too", bundle: AppBuild.resources)),
            ("a", String(localized: "Open the Archive's list, from a conversation too", bundle: AppBuild.resources)),
            ("s", String(localized: "Open the Seats page", bundle: AppBuild.resources)),
            ("j / k  ↓ / ↑", String(localized: "Next / previous row; in a session, scroll a few lines", bundle: AppBuild.resources)),
            ("↩", String(localized: "Open the highlighted row", bundle: AppBuild.resources)),
            ("h / l", String(localized: "Move the keys to the sidebar / the main pane", bundle: AppBuild.resources)),
            ("⇥ / ⇧⇥", String(localized: "Next / previous pane: sidebar, main pane, changes and files", bundle: AppBuild.resources)),
            ("J / K", String(localized: "Open the next / previous session with something new", bundle: AppBuild.resources)),
            (".", String(localized: "Repeat the last J or K", bundle: AppBuild.resources)),
            ("r", String(localized: "Reply: the session's composer or the card's reply box", bundle: AppBuild.resources)),
            ("g / G", String(localized: "Top / bottom of the main pane", bundle: AppBuild.resources)),
            ("⌃D / ⌃U", String(localized: "Half a page down / up", bundle: AppBuild.resources)),
            ("⌃F / ⌃B", String(localized: "A page down / up", bundle: AppBuild.resources)),
            ("Esc", String(localized: "Leave a text field", bundle: AppBuild.resources)),
            ("?", String(localized: "This list", bundle: AppBuild.resources)),
        ]), (String(localized: "In the Inbox", bundle: AppBuild.resources), [
            ("j / k", String(localized: "Next / previous conversation, in the list or in a conversation", bundle: AppBuild.resources)),
            ("↩ / o", String(localized: "Open the highlighted conversation", bundle: AppBuild.resources)),
            ("g g / G", String(localized: "First / last", bundle: AppBuild.resources)),
            ("/", String(localized: "Filter the list; Esc clears the filter", bundle: AppBuild.resources)),
            ("d", String(localized: "Switch between Inbox and Archive", bundle: AppBuild.resources)),
            ("u", String(localized: "Back to the list", bundle: AppBuild.resources)),
            ("1…9", String(localized: "Answer the card's option at once", bundle: AppBuild.resources)),
            ("e", String(localized: "Archive the conversation and return to the list", bundle: AppBuild.resources)),
            ("f", String(localized: "Show or hide the Files and Docs panel", bundle: AppBuild.resources)),
            ("Space / ⇧Space", String(localized: "Page down / up", bundle: AppBuild.resources)),
            ("↓ / ↑", String(localized: "In a conversation, scroll a few lines", bundle: AppBuild.resources)),
            ("↩", String(localized: "Send from the reply or message body, and archive the conversation", bundle: AppBuild.resources)),
            ("⌘↩", String(localized: "Send, and keep the conversation open for another message", bundle: AppBuild.resources)),
            ("⇧↩", String(localized: "换行", bundle: AppBuild.resources)),
        ])]
        #else
        return []
        #endif
    }()

    /// Esc in the composer: on the Mac it closes the completion list or leaves the composer and never interrupts.
    private static var composerEscape: (String, String) {
        #if os(macOS)
        ("Esc", String(localized: "Close the completion list, or leave the composer", bundle: AppBuild.resources))
        #else
        ("Esc", String(localized: "中断当前回合", bundle: AppBuild.resources))
        #endif
    }

    private static let groups: [(String, [(String, String)])] = navigation + [
        (String(localized: "全局", bundle: AppBuild.resources), [("⌘K", String(localized: "命令面板", bundle: AppBuild.resources)), ("⌘P", String(localized: "搜索当前工作区的文件", bundle: AppBuild.resources)), ("⌘N", String(localized: "新聊天", bundle: AppBuild.resources)), ("⌘O", String(localized: "在当前工作区新建会话", bundle: AppBuild.resources)), ("⌘,", String(localized: "设置", bundle: AppBuild.resources)),
                  ("⌘B", String(localized: "显示/隐藏侧栏", bundle: AppBuild.resources)), ("⌘E", String(localized: "显示/隐藏右栏（改动与文件）", bundle: AppBuild.resources)), ("⌥⌘T", String(localized: "切换主题", bundle: AppBuild.resources)), ("⌘/", String(localized: "键盘快捷键", bundle: AppBuild.resources))]),
        (String(localized: "前往", bundle: AppBuild.resources), goTo),
        (String(localized: "标签", bundle: AppBuild.resources), [("⇧⌘A", String(localized: "新会话标签", bundle: AppBuild.resources)), ("⇧⌘T", String(localized: "新终端", bundle: AppBuild.resources)), ("⇧⌘G", String(localized: "改动", bundle: AppBuild.resources)), ("⇧⌘E", String(localized: "文件", bundle: AppBuild.resources)), ("⇧⌘B", String(localized: "浏览器", bundle: AppBuild.resources)), ("⌘W", String(localized: "关闭标签", bundle: AppBuild.resources)), ("⌥⌘W", String(localized: "关闭文档标签", bundle: AppBuild.resources)),
                  ("⌥⌘1…9", String(localized: "第 N 个标签", bundle: AppBuild.resources)), ("⌥⇧[ / ⌥⇧]", String(localized: "上一个/下一个标签", bundle: AppBuild.resources))]),
        (String(localized: "会话", bundle: AppBuild.resources), [("⌘L", String(localized: "聚焦输入框", bundle: AppBuild.resources)), ("⌘F", String(localized: "在会话中查找", bundle: AppBuild.resources)), ("⇧⌘O", String(localized: "提问大纲", bundle: AppBuild.resources)), ("⇧⌘R", String(localized: "重命名", bundle: AppBuild.resources)),
                  ("⇧⌘⌫", String(localized: "归档", bundle: AppBuild.resources)), ("⇧⌘P", String(localized: "置顶/取消置顶工作区", bundle: AppBuild.resources))]),
        (String(localized: "输入框", bundle: AppBuild.resources), [("↩", String(localized: "发送", bundle: AppBuild.resources)), ("⇧↩", String(localized: "换行", bundle: AppBuild.resources)), ("⌘↩", String(localized: "换一种方式发送（排队 ↔ 立即）", bundle: AppBuild.resources)), ("↑", String(localized: "空输入框时调出上一条消息", bundle: AppBuild.resources)),
                   ("⇧⇥", String(localized: "切换权限模式", bundle: AppBuild.resources)), composerEscape]),
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                TextField("搜索快捷键", text: $query).textFieldStyle(.plain)
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(Self.groups, id: \.0) { title, items in
                        let shown = items.filter { query.isEmpty || $0.1.localizedCaseInsensitiveContains(query) || $0.0.contains(query) }
                        if !shown.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(title).font(.ui(size: 12, weight: .medium)).foregroundStyle(Theme.muted)
                                ForEach(shown, id: \.1) { key, label in
                                    HStack {
                                        Text(label)
                                        Spacer()
                                        Text(key).font(.ui(size: 12))
                                            .padding(.horizontal, 8).padding(.vertical, 2)
                                            .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 6))
                                    }
                                    .font(.ui(size: 13))
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
        .macOnly { $0.frame(width: 460, height: 520) }
    }
}
