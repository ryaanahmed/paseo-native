// The sidebar's controls on the Mac: the gear menu at its foot, the line that says a filter is on or projects are
// hidden, and the actions those, the View menu and a project's menu share. The phone and iPad keep their own title, search, filter row and footer.

import PaseoKit
import SwiftUI

/// One thing a sidebar control does. The gear menu, the View menu and the filter line all run these, so a menu item
/// does the same thing wherever it is drawn.
enum SidebarCommand: Equatable {
    case usage
    case settings
    case about
    case addMachine
    case manageMachines
    case addProject
    case shortcuts
    /// The gear's machine list: picking the machine shown alone shows every machine again.
    case toggleHost(String)
    /// View ▸ Hosts: nil shows every machine.
    case showHost(String?)
    /// History, Schedules and the session overview.
    case open(Destination)
    /// A label in View ▸ Filter by label; "" is the unlabelled entry.
    case toggleLabel(String)
    case clearLabels
    /// The filter line's Clear: every machine, no label filter. Hidden projects stay hidden.
    case clearFilters
    /// The Projects submenus: hide a shown project, show a hidden one.
    case toggleProject(String)
    /// A project's menu.
    case hideProject(String)
    /// A project's menu: hide every other project there is now; a project that appears later is shown.
    case showOnlyProject(String)
    /// The Projects submenus and the filter line's Show all.
    case showAllProjects

    /// The sheets the window owns. The sidebar presents them through its bindings.
    struct Sheets {
        var settings: () -> Void
        var addMachine: () -> Void

        /// For a command that opens no sheet.
        static var none: Sheets { Sheets(settings: {}, addMachine: {}) }
    }

    @MainActor func run(_ model: AppModel, sheets: Sheets) {
        switch self {
        case .usage:
            model.openUsage()
        case .settings, .about:
            // The About section is at the foot of the General tab.
            model.settingsTab = 0
            sheets.settings()
        case .manageMachines:
            model.settingsTab = 1
            sheets.settings()
        case .addMachine:
            sheets.addMachine()
        case .addProject:
            NotificationCenter.default.post(name: .addProject, object: nil)
        case .shortcuts:
            NotificationCenter.default.post(name: .showShortcuts, object: nil)
        case .toggleHost(let id):
            model.hostFilter = model.hostFilter == id ? nil : id
        case .showHost(let id):
            model.hostFilter = id
        case .open(let destination):
            model.destination = destination
            // Picking the page already shown opens its detail again on a narrow window.
            model.revealDetail += 1
        case .toggleLabel(let id):
            if model.labelFilter.contains(id) { model.labelFilter.remove(id) } else { model.labelFilter.insert(id) }
        case .clearLabels:
            model.labelFilter = []
        case .clearFilters:
            model.hostFilter = nil
            model.labelFilter = []
        case .toggleProject(let id):
            if model.hiddenProjects.contains(id) { model.hiddenProjects.remove(id) } else { model.hiddenProjects.insert(id) }
        case .hideProject(let id):
            model.hiddenProjects.insert(id)
        case .showOnlyProject(let id):
            let others = model.sidebarProjects.map(\.id).filter { $0 != id }
            model.hiddenProjects = Set(others)
        case .showAllProjects:
            model.hiddenProjects = []
        }
    }
}

/// The items of the sidebar's gear menu, top to bottom. Usage is there only while a machine runs ZeroSub.
enum SidebarGearItem: Equatable {
    case usage, settings, machines, projects, addProject, shortcuts, about

    static func items(hasUsage: Bool) -> [SidebarGearItem] {
        (hasUsage ? [.usage] : []) + [.settings, .machines, .projects, .addProject, .shortcuts, .about]
    }

    /// What the item runs; machines and projects are submenus and run nothing themselves.
    var command: SidebarCommand? {
        switch self {
        case .usage: .usage
        case .settings: .settings
        case .machines, .projects: nil
        case .addProject: .addProject
        case .shortcuts: .shortcuts
        case .about: .about
        }
    }
}

/// What the filter line above the sidebar's rows says: a machine or label filter, hidden projects, or both.
struct SidebarFilterSummary: Equatable {
    enum Filter: Equatable {
        case host(String)
        case label
        case hostAndLabel(String)
    }

    var filter: Filter?
    var hidden = SidebarContent.Hidden()

    /// Nil while every session is shown.
    @MainActor static func of(_ model: AppModel, hidden: SidebarContent.Hidden) -> SidebarFilterSummary? {
        // A machine that went away clears the filter; until then its id stands in for its name.
        let host = model.hostFilter.map { id in model.host(id)?.label ?? id }
        let labels = !model.labelFilter.isEmpty
        var summary = SidebarFilterSummary(hidden: hidden)
        switch (host, labels) {
        case (nil, false): summary.filter = nil
        case (nil, true): summary.filter = .label
        case (let h?, false): summary.filter = .host(h)
        case (let h?, true): summary.filter = .hostAndLabel(h)
        }
        return summary.filter == nil && hidden.projects == 0 ? nil : summary
    }

    var filterText: String? {
        switch filter {
        case nil: nil
        case .host(let h): String(localized: "Showing \(h)", bundle: AppBuild.resources)
        case .label: String(localized: "Filtered by label", bundle: AppBuild.resources)
        case .hostAndLabel(let h): String(localized: "Showing \(h), filtered by label", bundle: AppBuild.resources)
        }
    }

    /// "3 projects hidden", and how many of their rows wait on him when any do.
    var hiddenText: String? {
        let n = hidden.projects, waiting = hidden.needsYou
        guard n > 0 else { return nil }
        switch (n == 1, waiting) {
        case (true, 0): return String(localized: "1 project hidden", bundle: AppBuild.resources)
        case (false, 0): return String(localized: "\(n) projects hidden", bundle: AppBuild.resources)
        case (true, 1): return String(localized: "1 project hidden, 1 needs you", bundle: AppBuild.resources)
        case (true, _): return String(localized: "1 project hidden, \(waiting) need you", bundle: AppBuild.resources)
        case (false, 1): return String(localized: "\(n) projects hidden, 1 needs you", bundle: AppBuild.resources)
        case (false, _): return String(localized: "\(n) projects hidden, \(waiting) need you", bundle: AppBuild.resources)
        }
    }
}

/// The sidebar's grouping and sort, as the Settings pickers and the phone's filter menu write them.
enum SidebarOrderSettings {
    @MainActor static func grouping(_ model: AppModel) -> Binding<SidebarGrouping> {
        Binding(get: { model.grouping }, set: { model.grouping = $0 })
    }

    /// Choosing manual order first freezes the order on screen (`selectSort`).
    @MainActor static func sort(_ model: AppModel) -> Binding<SidebarSort> {
        Binding(get: { model.sort }, set: { model.selectSort($0) })
    }
}

#if os(macOS)
/// One quiet line above the sidebar's rows while a machine or label filter or hidden projects leave sessions out.
/// Clear lifts the machine and label filter, Show all the hidden projects; each touches only its own.
struct SidebarFilterLine: View {
    @Environment(AppModel.self) private var model
    let hidden: SidebarContent.Hidden

    private func run(_ command: SidebarCommand) { command.run(model, sheets: .none) }

    var body: some View {
        #if DEBUG
        let _ = SidebarLayoutCounters.filterLineCount += 1
        #endif
        if let summary = SidebarFilterSummary.of(model, hidden: hidden) {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease").font(.ui(size: 11))
                Text([summary.filterText, summary.hiddenText].compactMap { $0 }.joined(separator: " · "))
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(hidden.needsYou > 0 ? Theme.foreground : Theme.muted)
                Spacer(minLength: 4)
                if summary.filter != nil {
                    Button("Clear") { run(.clearFilters) }.buttonStyle(.plain).foregroundStyle(Theme.accent)
                }
                if summary.hidden.projects > 0 {
                    Button("Show all") { run(.showAllProjects) }.buttonStyle(.plain).foregroundStyle(Theme.accent)
                }
            }
            .font(.ui(size: 12))
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 18)
            .padding(.top, 2)
            .padding(.bottom, 4)
        }
    }
}

/// Every project the sidebar can show, ticked while shown; a click hides or shows it. The gear and the View menu.
struct SidebarProjectsMenu: View {
    let model: AppModel

    private func run(_ command: SidebarCommand) { command.run(model, sheets: .none) }

    var body: some View {
        #if DEBUG
        let _ = SidebarLayoutCounters.projectsMenuCount += 1
        #endif
        // Only the project list and the hidden set: a session's status changing runs nothing here.
        let projects = model.sidebarProjects
        Menu("Projects", systemImage: "folder") {
            ForEach(projects) { p in
                Toggle(p.name, isOn: Binding(get: { !model.hiddenProjects.contains(p.id) }, set: { _ in run(.toggleProject(p.id)) }))
            }
            Divider()
            Button("Show all projects") { run(.showAllProjects) }.disabled(model.hiddenProjects.isEmpty)
        }
    }
}

/// The sidebar's one footer button: a gear whose menu holds usage, settings, machines, add project, shortcuts and
/// About. Its own view, so a machine's latency changing redraws the gear and not the session list.
struct SidebarGearMenu: View {
    @Environment(AppModel.self) private var model
    @Binding var showSettings: Bool
    @Binding var showAddHost: Bool

    private var sheets: SidebarCommand.Sheets {
        SidebarCommand.Sheets(settings: { showSettings = true }, addMachine: { showAddHost = true })
    }

    private func run(_ command: SidebarCommand) { command.run(model, sheets: sheets) }

    var body: some View {
        #if DEBUG
        let _ = SidebarLayoutCounters.gearMenuCount += 1
        #endif
        Menu {
            ForEach(SidebarGearItem.items(hasUsage: !model.zeroSubHosts.isEmpty), id: \.self) { item in
                switch item {
                case .usage:
                    Button("用量", systemImage: "gauge.with.dots.needle.50percent") { run(.usage) }
                case .settings:
                    Button("设置…", systemImage: "gearshape") { run(.settings) }
                        .keyboardShortcut(",", modifiers: .command)
                    Divider()
                case .machines:
                    machines
                case .projects:
                    SidebarProjectsMenu(model: model)
                case .addProject:
                    Button("添加项目…", systemImage: "folder.badge.plus") { run(.addProject) }
                    Divider()
                case .shortcuts:
                    Button("键盘快捷键", systemImage: "keyboard") { run(.shortcuts) }
                case .about:
                    Button("关于", systemImage: "info.circle") { run(.about) }
                }
            }
        } label: {
            Image(systemName: "gearshape")
                .font(.ui(size: 16, weight: .medium))
                .foregroundStyle(Theme.muted)
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("设置")
        .accessibilityLabel("设置")
        .padding(4)
        .compatibleGlassEffect(in: Capsule(), interactive: true)
    }

    /// Each machine with its state (pick one to show it alone), then add and manage.
    private var machines: some View {
        Menu("Hosts", systemImage: "server.rack") {
            Section("机器") {
                ForEach(model.hosts) { h in
                    Button { run(.toggleHost(h.id)) } label: {
                        Label(h.label + "　" + (h.latencyText ?? h.state.label),
                              systemImage: model.hostFilter == h.id ? "checkmark" : h.state == .connected ? "circle.fill" : "circle")
                    }
                }
                if model.hostFilter != nil { Button("显示全部机器") { run(.showHost(nil)) } }
            }
            Divider()
            Button("添加机器…", systemImage: "plus") { run(.addMachine) }
            Button("管理机器…", systemImage: "server.rack") { run(.manageMachines) }
        }
    }
}
#endif
