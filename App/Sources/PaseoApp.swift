import PaseoKit
import SwiftUI

public struct PaseoApp: App {
    @State private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @AppStorage("menuBarExtra", store: AppDefaults.store) private var menuBarExtra = true
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    #endif

    static let mainWindowId = "main"

    public init() {
        #if os(macOS)
        let entry = SuspendingClock.now
        if !AppDefaults.isTesting {
            StallRecorder.shared.beginLaunch(at: entry)
            StallRecorder.shared.start(at: entry)
        }
        #endif
        AppFont.registerRenderingDefaults()
        AppBuild.prepareDevelopmentPreferences()
        #if os(macOS)
        if !AppDefaults.isTesting { StallRecorder.shared.observeUserEvents() }
        #endif
        #if DEBUG
        let model = AppDefaults.isTesting ? AppModel(testHosts: []) : AppModel()
        #else
        let model = AppModel()
        #endif
        _model = State(initialValue: model)
    }

    public var body: some Scene {
        WindowGroup(id: Self.mainWindowId) {
            Group {
                #if DEBUG && os(macOS)
                if AppDefaults.isTesting {
                    EmptyView()
                } else if ProcessInfo.processInfo.environment["PASEO_PREVIEW_LINKS"] == "1" {
                    WebLinkPreview()
                } else { RootView() }
                #else
                RootView()
                #endif
            }
                .environment(model)
                .appTheme()
                .task {
                    #if DEBUG && os(macOS)
                    if AppDefaults.isTesting || ProcessInfo.processInfo.environment["PASEO_PREVIEW_LINKS"] == "1" { return }
                    #endif
                    #if os(macOS)
                    appDelegate.model = model
                    #endif
                    await model.start()
                }
                .onChange(of: scenePhase) { _, phase in
                    model.setAppVisible(phase == .active)
                }
                // paseonative:// links from notifications, copied session links, or `open` in a terminal.
                .onOpenURL { url in
                    if let (s, a) = SessionLink.parse(url) {
                        model.revealDetail += 1
                        model.open(AgentRef(serverId: s, agentId: a))
                    }
                }
                #if os(macOS)
                // 链接交给已打开的窗口处理。不写这句的话，SwiftUI 每收到一个链接就新开一个窗口，而且新窗口什么都没选中。
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1320, height: 880)
        // Tests run inside this app and build their own offscreen windows; a main window would land on the user's screen.
        .defaultLaunchBehavior(AppDefaults.isTesting ? .suppressed : .automatic)
        #endif
        .commands { AppCommands(model: model) }
        #if os(macOS)
        WindowGroup("会话", for: AgentRef.self) { $ref in
            if let ref { MessageSessionWindow(initial: ref).environment(model).appTheme() }
        }
        .defaultSize(width: 900, height: 760)
        // 点开的图片：独立窗口，可以最大化、全屏。
        WindowGroup("图片", for: ImageWindowID.self) { $id in
            if let id { ImageWindowContent(id: id.id).appTheme() }
        }
        .defaultSize(width: 1100, height: 820)
        // 按图片比例开窗口（ImageWindowContent 给出理想尺寸），不超出屏幕可用区域。
        .defaultWindowPlacement { content, context in
            let ideal = content.sizeThatFits(.unspecified)
            let visible = context.defaultDisplay.visibleRect.size
            return WindowPlacement(size: CGSize(width: min(ideal.width, visible.width * 0.92), height: min(ideal.height, visible.height * 0.92)))
        }
        .restorationBehavior(.disabled)
        MenuBarExtra(isInserted: AppDefaults.isTesting ? .constant(false) : $menuBarExtra) {
            MenuBarContent().environment(model).appTheme()
        } label: {
            MenuBarLabel().environment(model)
        }
        .menuBarExtraStyle(.window)
        #endif
    }
}

/// Menu bar and shortcuts. Official: keyboard/keyboard-shortcuts.ts.
struct AppCommands: Commands {
    let model: AppModel

    private func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: nil) }
    private func tab(_ command: WorkspaceTabCommand) { NotificationCenter.default.post(name: .workspaceTabCommand, object: command) }

    private func togglePin() {
        guard let ref = model.currentWorkspace, let host = model.host(ref.serverId), let w = host.workspaces[ref.workspaceId] else { return }
        Task { try? await host.pinWorkspace(w.id, pinned: w.pinnedAt == nil) }
    }

    private func closeWindow() {
        #if os(macOS)
        NSApp.keyWindow?.performClose(nil)
        #endif
    }

    #if os(macOS)
    /// View menu: the pages and filters the sidebar's filter row held before it moved here.
    private func sidebar(_ command: SidebarCommand) {
        command.run(model, sheets: .init(settings: { post(.openSettings) }, addMachine: {}))
    }

    @ViewBuilder private var sidebarViewItems: some View {
        Button("会话历史") { sidebar(.open(.history)) }.keyboardShortcut("y", modifiers: .command)
        Button("计划任务") { sidebar(.open(.schedules)) }
        Button("会话总览") { sidebar(.open(.overview)) }
        Menu("Hosts") {
            Toggle("全部主机", isOn: Binding(get: { model.hostFilter == nil }, set: { _ in sidebar(.showHost(nil)) }))
            Divider()
            ForEach(model.hosts) { h in
                Toggle(h.label, isOn: Binding(get: { model.hostFilter == h.id }, set: { _ in sidebar(.showHost(h.id)) }))
            }
        }
        // Its own view: it reads the sidebar's content, which changes far more often than the rest of the menu bar.
        SidebarProjectsMenu(model: model)
        let labels = model.allLabels
        if !labels.isEmpty {
            Menu("按标签筛选") {
                ForEach(labels) { l in
                    Toggle(l.name, isOn: Binding(get: { model.labelFilter.contains(l.id) }, set: { _ in sidebar(.toggleLabel(l.id)) }))
                }
                Toggle("无标签", isOn: Binding(get: { model.labelFilter.contains("") }, set: { _ in sidebar(.toggleLabel("")) }))
                Divider()
                Button("清除筛选") { sidebar(.clearLabels) }.disabled(model.labelFilter.isEmpty)
            }
        }
    }
    #endif

    var body: some Commands {
        #if DEBUG
        let _ = SidebarLayoutCounters.commandsCount += 1
        #endif
        CommandGroup(replacing: .newItem) {
            // In the inbox ⌘N writes a new message; everywhere else it starts a new chat.
            if model.newItemAction == .newMessage {
                Button("New Message") { model.performNewItem() }.keyboardShortcut("n", modifiers: .command)
            } else {
                Button("新聊天") { model.performNewItem() }.keyboardShortcut("n", modifiers: .command)
            }
        }
        CommandGroup(replacing: .appSettings) {
            Button("设置…") { post(.openSettings) }.keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(after: .sidebar) {
            Button("显示/隐藏侧栏") { post(.toggleSidebar) }.keyboardShortcut("b", modifiers: .command)
            Button("显示/隐藏右栏") { tab(.toggleExplorer) }.keyboardShortcut("e", modifiers: .command)
            Button("切换主题（跟随系统 / 浅色 / 深色）") { post(.cycleAppearance) }.keyboardShortcut("t", modifiers: [.command, .option])
            #if os(macOS)
            Divider()
            sidebarViewItems
            #endif
        }
        CommandMenu("前往") {
            Button("命令面板…") { post(.openCommandPalette) }.keyboardShortcut("k", modifiers: .command)
            Button("搜索文件…") { post(.searchFiles) }.keyboardShortcut("p", modifiers: .command)
            #if os(iOS)
            Button("会话历史") { model.destination = .history }.keyboardShortcut("y", modifiers: .command)
            #endif
            Button("项目") { model.destination = .projects }.keyboardShortcut("p", modifiers: [.command, .option])
            #if os(macOS)
            Button("Inbox") { model.openInbox() }.keyboardShortcut("i", modifiers: .command).disabled(!model.inbox.isShown)
            #endif
            Divider()
            Button("上一个会话") { model.step(-1) }.keyboardShortcut("[", modifiers: .command)
            Button("下一个会话") { model.step(1) }.keyboardShortcut("]", modifiers: .command)
            ForEach(1..<10) { n in
                Button("第 \(n) 个会话") {
                    let list = model.orderedSessions
                    if list.indices.contains(n - 1) { model.open(list[n - 1]) }
                }
                .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
            }
        }
        CommandGroup(replacing: .saveItem) {
            Button("关闭标签") {
                if model.currentWorkspace != nil { tab(.closeCurrent) } else { closeWindow() }
            }
            .keyboardShortcut("w", modifiers: .command)
        }
        CommandGroup(replacing: .help) {
            Button("键盘快捷键") { post(.showShortcuts) }.keyboardShortcut("/", modifiers: .command)
            #if os(macOS)
            Link("Paseo 官网", destination: URL(string: "https://paseo.sh")!)
            #endif
        }
        CommandMenu("标签") {
            Button("新会话标签") { tab(.newAgent) }.keyboardShortcut("a", modifiers: [.command, .shift])
            Button("在当前工作区新建会话") { tab(.newAgent) }.keyboardShortcut("o", modifiers: .command)
            Button("新终端") { tab(.newTerminal) }.keyboardShortcut("t", modifiers: [.command, .shift])
            Button("改动") { tab(.changes) }.keyboardShortcut("g", modifiers: [.command, .shift])
            Button("文件") { tab(.files) }.keyboardShortcut("e", modifiers: [.command, .shift])
            Button("浏览器…") { tab(.browser) }.keyboardShortcut("b", modifiers: [.command, .shift])
            Divider()
            Button("关闭文档标签") { tab(.closeDocuments) }.keyboardShortcut("w", modifiers: [.command, .option])
            Divider()
            Button("上一个标签") { tab(.step(-1)) }.keyboardShortcut("[", modifiers: [.option, .shift])
            Button("下一个标签") { tab(.step(1)) }.keyboardShortcut("]", modifiers: [.option, .shift])
            ForEach(1..<10) { n in
                Button("第 \(n) 个标签") { tab(.index(n - 1)) }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: [.command, .option])
            }
        }
        CommandMenu("会话") {
            Button("聚焦输入框") { post(.focusComposer) }.keyboardShortcut("l", modifiers: .command)
            Button("在会话中查找") { post(.findInSession) }.keyboardShortcut("f", modifiers: .command)
            Button("提问大纲") { post(.showOutline) }.keyboardShortcut("o", modifiers: [.command, .shift])
            Button("重命名…") { post(.renameCurrent) }.keyboardShortcut("r", modifiers: [.command, .shift])
            Button("归档") { post(.archiveCurrent) }.keyboardShortcut(.delete, modifiers: [.command, .shift])
            Button("置顶/取消置顶工作区") { togglePin() }.keyboardShortcut("p", modifiers: [.command, .shift])
        }
    }
}

#if os(macOS)
/// The message window's session and the way back to the sessions it came from. Each session it showed
/// keeps its reading position on the return path, and its display items in the window's own caches, so
/// going back, or to a session it showed before, takes in what changed instead of building every
/// display item again. The caches are the window's own: a session can be on screen here and in the
/// main window at once, and a display cache serves one session view.
@Observable @MainActor final class MessageWindowPath {
    private(set) var current: AgentRef
    private(set) var reading = TimelineReadingState()
    private(set) var returnPath: [(ref: AgentRef, reading: TimelineReadingState)] = []
    @ObservationIgnored let displayCaches = SessionDisplayCaches()

    init(initial: AgentRef) { current = initial }

    /// The display cache of the session on screen.
    var displayCache: DisplayItemCache { displayCaches.cache(for: current) }

    /// A message's sender, opened from the session on screen.
    func open(_ target: AgentRef) {
        guard target != current else { return }
        returnPath.append((current, reading))
        reading = TimelineReadingState()
        current = target
    }

    /// Back to the session the one on screen was opened from, at the position it was read.
    func goBack() {
        guard let source = returnPath.popLast() else { return }
        source.reading.restoreOnNextAppearance = true
        reading = source.reading
        current = source.ref
    }
}

private struct MessageSessionWindow: View {
    @Environment(AppModel.self) private var model
    @State private var path: MessageWindowPath
    init(initial: AgentRef) { _path = State(initialValue: MessageWindowPath(initial: initial)) }
    var body: some View {
        VStack(spacing: 0) {
            if !path.returnPath.isEmpty {
                Button("返回来源会话", systemImage: "arrow.uturn.backward") { path.goBack() }.padding(10)
            }
            if let host = model.host(path.current.serverId) {
                AgentView(host: host, agentId: path.current.agentId, workspace: model.workspace(of: path.current),
                          reading: path.reading, displayCache: path.displayCache,
                          messageNavigation: { [path] target in path.open(target) }).id(path.current)
            } else { Text("发送方主机尚未添加") }
        }.frame(minWidth: 480, minHeight: 400)
    }
}
#endif
