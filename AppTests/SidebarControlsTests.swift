import Foundation
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The Mac sidebar's gear menu, the View menu's sidebar items, the filter line, the Settings pickers and hidden
/// projects, run through the commands and the store without a window.
@Suite(.serialized) @MainActor struct SidebarControlsTests {
    /// Records which sheet a command asked for.
    final class SheetLog {
        var settings = 0
        var addMachine = 0
        var sheets: SidebarCommand.Sheets {
            SidebarCommand.Sheets(settings: { self.settings += 1 }, addMachine: { self.addMachine += 1 })
        }
    }

    /// Counts posts of one notification; posted and read on the main thread.
    final class PostCount: @unchecked Sendable {
        var count = 0
    }

    /// Counts posts of one notification while `body` runs.
    func posts(_ name: Notification.Name, during body: () -> Void) -> Int {
        let posted = PostCount()
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in posted.count += 1 }
        body()
        NotificationCenter.default.removeObserver(token)
        return posted.count
    }

    /// Hidden projects and the manual order are stored, and the next suite's model reads them: each test that sets
    /// them calls `reset` before it ends.
    func model(projects: Int = 3) throws -> AppModel {
        let model = try SidebarTestFixture.model(projects: projects)
        reset(model)
        return model
    }

    func reset(_ model: AppModel) {
        model.hiddenProjects = []
        model.projectOrder = []
        model.workspaceOrder = [:]
        model.labelFilter = []
        model.hostFilter = nil
        model.search = ""
        model.projectAliases = [:]
        model.grouping = .project
        model.sort = .created
    }

    /// The fixture's project groups are named after their directories.
    func projectId(_ n: Int) -> String { "project:project-\(n)" }

    // MARK: Gear menu

    @Test func theGearListsItsItemsInOrderWithUsageOnlyWhenZeroSubRuns() {
        #expect(SidebarGearItem.items(hasUsage: true) == [.usage, .settings, .machines, .projects, .addProject, .shortcuts, .about])
        #expect(SidebarGearItem.items(hasUsage: false) == [.settings, .machines, .projects, .addProject, .shortcuts, .about])
        #expect(SidebarGearItem.usage.command == .usage)
        #expect(SidebarGearItem.settings.command == .settings)
        #expect(SidebarGearItem.machines.command == nil)
        #expect(SidebarGearItem.projects.command == nil)
        #expect(SidebarGearItem.addProject.command == .addProject)
        #expect(SidebarGearItem.shortcuts.command == .shortcuts)
        #expect(SidebarGearItem.about.command == .about)
    }

    /// Each item does what the footer button or help menu item it replaces did.
    @Test func theGearsCommandsDoWhatTheFooterDid() throws {
        let model = try model()
        let log = SheetLog()

        // Settings and About: the General tab.
        model.settingsTab = 1
        SidebarCommand.settings.run(model, sheets: log.sheets)
        #expect(model.settingsTab == 0 && log.settings == 1)
        model.settingsTab = 1
        SidebarCommand.about.run(model, sheets: log.sheets)
        #expect(model.settingsTab == 0 && log.settings == 2)

        // Machines: manage opens the Hosts tab, add opens the pairing sheet.
        SidebarCommand.manageMachines.run(model, sheets: log.sheets)
        #expect(model.settingsTab == 1 && log.settings == 3)
        SidebarCommand.addMachine.run(model, sheets: log.sheets)
        #expect(log.addMachine == 1)

        // Add project and shortcuts post what the window answers.
        #expect(posts(.addProject) { SidebarCommand.addProject.run(model, sheets: log.sheets) } == 1)
        #expect(posts(.showShortcuts) { SidebarCommand.shortcuts.run(model, sheets: log.sheets) } == 1)

        // Usage goes through `openUsage`, which does nothing without a ZeroSub host.
        model.destination = .history
        SidebarCommand.usage.run(model, sheets: log.sheets)
        #expect(model.destination == .history)
    }

    @Test func theGearsMachineListShowsOneMachineAndTogglesBack() throws {
        let model = try model()
        defer { reset(model) }
        let id = try #require(model.hosts.first).id
        SidebarCommand.toggleHost(id).run(model, sheets: .none)
        #expect(model.hostFilter == id)
        SidebarCommand.toggleHost(id).run(model, sheets: .none)
        #expect(model.hostFilter == nil)
    }

    // MARK: View menu

    @Test func theViewMenuOpensPagesAndSetsFilters() throws {
        let model = try model()
        defer { reset(model) }
        let id = try #require(model.hosts.first).id

        // History, Schedules, Overview: what the sidebar's icons did.
        for page in [Destination.history, .schedules, .overview] {
            let reveal = model.revealDetail
            SidebarCommand.open(page).run(model, sheets: .none)
            #expect(model.destination == page)
            #expect(model.revealDetail == reveal + 1)
        }

        // Hosts: one machine, then all.
        SidebarCommand.showHost(id).run(model, sheets: .none)
        #expect(model.hostFilter == id)
        SidebarCommand.showHost(nil).run(model, sheets: .none)
        #expect(model.hostFilter == nil)

        // Labels toggle, and clear empties the filter.
        SidebarCommand.toggleLabel("bug").run(model, sheets: .none)
        SidebarCommand.toggleLabel("").run(model, sheets: .none)
        #expect(model.labelFilter == ["bug", ""])
        SidebarCommand.toggleLabel("bug").run(model, sheets: .none)
        #expect(model.labelFilter == [""])
        SidebarCommand.clearLabels.run(model, sheets: .none)
        #expect(model.labelFilter.isEmpty)
    }

    // MARK: Settings

    /// The pickers write what the old grouping and sort menu wrote: choosing manual order freezes the order on screen.
    @Test func theSettingsPickersWriteTheModelsGroupingAndSort() throws {
        let model = try model()
        defer { reset(model) }
        let before = model.groups.map(\.id)
        model.projectOrder = []

        SidebarOrderSettings.grouping(model).wrappedValue = .status
        #expect(model.grouping == .status)
        SidebarOrderSettings.grouping(model).wrappedValue = .project
        #expect(model.grouping == .project)

        SidebarOrderSettings.sort(model).wrappedValue = .updated
        #expect(model.sort == .updated)
        SidebarOrderSettings.sort(model).wrappedValue = .created
        SidebarOrderSettings.sort(model).wrappedValue = .manual
        #expect(model.sort == .manual)
        #expect(Array(model.projectOrder.prefix(before.count)) == before)
        #expect(SidebarOrderSettings.sort(model).wrappedValue == .manual)
    }

    // MARK: Filter line

    @Test func theFilterLineShowsOnlyWhileSomethingIsLeftOut() throws {
        let model = try model()
        defer { reset(model) }
        let host = try #require(model.hosts.first)
        #expect(SidebarFilterSummary.of(model, hidden: .init()) == nil)

        model.hostFilter = host.id
        #expect(SidebarFilterSummary.of(model, hidden: .init())?.filter == .host(host.label))
        model.labelFilter = ["bug"]
        #expect(SidebarFilterSummary.of(model, hidden: .init())?.filter == .hostAndLabel(host.label))
        model.hostFilter = nil
        let labelOnly = try #require(SidebarFilterSummary.of(model, hidden: .init()))
        #expect(labelOnly.filter == .label)
        #expect(labelOnly.filterText != nil && labelOnly.hiddenText == nil)

        // Hidden projects alone are enough for a line; Clear leaves them hidden.
        model.labelFilter = []
        let hidden = SidebarContent.Hidden(projects: 2, needsYou: 0)
        let line = try #require(SidebarFilterSummary.of(model, hidden: hidden))
        #expect(line.filter == nil && line.filterText == nil && line.hiddenText != nil)

        model.hostFilter = host.id
        model.hiddenProjects = [projectId(0)]
        SidebarCommand.clearFilters.run(model, sheets: .none)
        #expect(model.hostFilter == nil && model.labelFilter.isEmpty)
        #expect(model.hiddenProjects == [projectId(0)])
    }

    @Test func theCountLineSaysHowManyAreHiddenAndHowManyNeedHim() {
        func text(_ projects: Int, _ needsYou: Int) -> String? {
            SidebarFilterSummary(hidden: .init(projects: projects, needsYou: needsYou)).hiddenText
        }
        #expect(text(0, 0) == nil)
        // Each case is its own whole sentence, with its numbers in it.
        let cases = [(1, 0), (3, 0), (1, 1), (1, 2), (3, 1), (3, 2)]
        let texts = cases.compactMap { text($0.0, $0.1) }
        #expect(texts.count == cases.count)
        #expect(Set(texts).count == cases.count)
        #expect(texts[1].contains("3"))
        #expect(texts[5].contains("3") && texts[5].contains("2"))
    }

    // MARK: Hidden projects

    @Test func hidingAProjectTakesItOutOfTheSidebarOnly() throws {
        let model = try model()
        defer { reset(model) }
        let host = try #require(model.hosts.first)
        let hidden = projectId(1)
        #expect(model.makeSidebar().groups.map(\.id).contains(hidden))

        SidebarCommand.hideProject(hidden).run(model, sheets: .none)
        #expect(model.hiddenProjects == [hidden])
        #expect(AppDefaults.store.stringArray(forKey: "sidebar.hiddenProjects") == [hidden])

        let content = model.makeSidebar()
        #expect(!content.groups.map(\.id).contains(hidden))
        #expect(content.groups.count == 2)
        #expect(content.hidden == .init(projects: 1, needsYou: 0))
        // Still listed, so the Projects menus can bring it back.
        #expect(content.projects.map(\.id) == [projectId(0), projectId(1), projectId(2)])

        // Every other reader still has it: the whole-table groups, and the palette's source, which lists each host's
        // live top-level sessions.
        #expect(model.groups.map(\.id).contains(hidden))
        let paletteSessions = host.agents.values.filter { $0.archivedAt == nil && !host.isNested($0) }
        #expect(paletteSessions.filter { $0.cwd == "/test/project-1" }.count == 16)

        // Toggling it shows it again.
        SidebarCommand.toggleProject(hidden).run(model, sheets: .none)
        #expect(model.hiddenProjects.isEmpty)
        #expect(model.makeSidebar().groups.map(\.id).contains(hidden))
        #expect(model.makeSidebar().hidden == .init())
    }

    @Test func showOnlyHidesEveryOtherProjectAndShowAllBringsThemBack() throws {
        let model = try model()
        defer { reset(model) }
        SidebarCommand.showOnlyProject(projectId(2)).run(model, sheets: .none)
        #expect(model.hiddenProjects == [projectId(0), projectId(1)])
        let content = model.makeSidebar()
        #expect(content.groups.map(\.id) == [projectId(2)])
        #expect(content.hidden.projects == 2)

        SidebarCommand.showAllProjects.run(model, sheets: .none)
        #expect(model.hiddenProjects.isEmpty)
        #expect(model.makeSidebar().groups.count == 3)
    }

    @Test func aHiddenProjectWithASessionWaitingOnHimIsCounted() throws {
        let model = try model()
        defer { reset(model) }
        let host = try #require(model.hosts.first)
        host.agents["asks"] = Agent(["id": "asks", "workspaceId": "p1-w2", "cwd": "/test/project-1", "status": "idle",
                                     "requiresAttention": .bool(true), "attentionReason": "completed",
                                     "createdAt": .string(Date(timeIntervalSince1970: 5000).ISO8601Format())])
        model.hiddenProjects = [projectId(1)]
        #expect(model.makeSidebar().hidden == .init(projects: 1, needsYou: 1))

        // The same holds when the sidebar groups by status: the row leaves its status group and is counted.
        model.grouping = .status
        let byStatus = model.makeSidebar()
        #expect(byStatus.hidden == .init(projects: 1, needsYou: 1))
        #expect(!byStatus.groups.flatMap(\.rows).contains { $0.agent.cwd == "/test/project-1" })
        #expect(byStatus.groups.flatMap(\.rows).contains { $0.agent.cwd == "/test/project-0" })
    }

    @Test func anIdStoredForAProjectThatHasGoneIsNotCounted() throws {
        let model = try model()
        defer { reset(model) }
        model.hiddenProjects = ["project:gone", projectId(0)]
        let content = model.makeSidebar()
        #expect(content.hidden.projects == 1)
        #expect(content.groups.count == 2)
    }

    /// ⌘1…9 and ⌘[ ⌘] walk the sidebar's rows, so they skip a hidden project's sessions.
    @Test func stepKeysSkipHiddenProjects() throws {
        let model = try model()
        defer { reset(model) }
        #expect(model.orderedSessions.contains { $0.agentId.hasPrefix("p2-") })
        model.hiddenProjects = [projectId(2)]
        let ordered = model.orderedSessions
        #expect(!ordered.isEmpty)
        #expect(!ordered.contains { $0.agentId.hasPrefix("p2-") })
        #expect(model.groups.flatMap(\.rows).contains { $0.agent.id.hasPrefix("p2-") })
    }
}
