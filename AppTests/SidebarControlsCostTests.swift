import AppKit
import Observation
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// What the sidebar's Mac controls and the menu bar's commands cost per sidebar change, and that each control draws,
/// mounted in offscreen windows that never show.
@Suite(.serialized) @MainActor struct SidebarControlsCostTests {
    func model() throws -> AppModel {
        let model = try SidebarTestFixture.model(projects: 6)
        model.hiddenProjects = []
        model.labelFilter = []
        model.projectAliases = [:]
        return model
    }

    /// Lays the view out every 10 ms for `duration`, so tasks and observation updates run between passes.
    func pump(_ view: NSView, _ duration: Duration) async {
        let deadline = ContinuousClock.now.advanced(by: duration)
        repeat {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
    }

    /// Counts how many times the reads `body` makes are invalidated while `change` runs, re-reading after each.
    final class Invalidations: @unchecked Sendable {
        var count = 0
        var armed = false
    }

    /// `body` runs once, here, inside the tracking.
    func track(_ body: () -> Void, into counter: Invalidations) {
        counter.armed = true
        withObservationTracking { body() } onChange: { counter.count += 1; counter.armed = false }
    }

    /// Twenty session status changes, each one derived into the sidebar's content before the next. Counts body runs
    /// of the mounted sidebar controls, and invalidations of the menu bar commands' body and the Projects menu's
    /// body, which are read under observation tracking because a menu bar cannot be mounted offscreen.
    @Test func aSessionStatusChangeRunsNoMenuOrGearBody() async throws {
        let model = try model()
        let host = try #require(model.hosts.first)
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 800), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        // The real sidebar (filter line and gear inside it), and the Projects menu on its own, as the View menu holds it.
        let view = NSHostingView(rootView: VStack(spacing: 0) {
            SidebarProjectsMenu(model: model)
            SidebarView(showSettings: .constant(false), showAddHost: .constant(false))
        }.environment(model))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 800)
        #expect(await eventually { view.layoutSubtreeIfNeeded(); return model.sidebarContent != nil })
        await pump(view, .milliseconds(300))
        #expect(SidebarLayoutCounters.projectsMenuCount > 0)
        #expect(SidebarLayoutCounters.gearMenuCount > 0)
        #expect(SidebarLayoutCounters.filterLineCount > 0)

        SidebarLayoutCounters.projectsMenuCount = 0
        SidebarLayoutCounters.gearMenuCount = 0
        SidebarLayoutCounters.filterLineCount = 0
        SidebarLayoutCounters.rowCount = 0
        let commands = Invalidations(), projectsMenu = Invalidations()
        let readCommands = { _ = AppCommands(model: model).body }
        let readProjectsMenu = { _ = SidebarProjectsMenu(model: model).body }

        // A session status change is a sidebar change: its row's mark changes. One change first, counted on its own:
        // the head's runs showed one Projects menu body run in twenty changes, with no invalidation of its reads, so
        // the per-step counts say whether it lands on the first change only or recurs.
        var changes = 0
        var menuRunsPerStep: [Int] = []
        for step in 0..<21 {
            if !commands.armed { track(readCommands, into: commands) }
            if !projectsMenu.armed { track(readProjectsMenu, into: projectsMenu) }
            let menuRuns = SidebarLayoutCounters.projectsMenuCount
            let before = model.sidebarContent
            var raw = try #require(host.agents["p5-w7-s1"]?.raw.objectValue)
            raw["status"] = step % 2 == 0 ? "running" : "idle"
            host.agents["p5-w7-s1"] = Agent(.object(raw))
            if await eventually({ view.layoutSubtreeIfNeeded(); return model.sidebarContent != before }), step > 0 { changes += 1 }
            await pump(view, .milliseconds(30))
            menuRunsPerStep.append(SidebarLayoutCounters.projectsMenuCount - menuRuns)
        }
        let firstChangeMenuRuns = menuRunsPerStep[0]
        let projectsMenuRuns = menuRunsPerStep.dropFirst().reduce(0, +)
        let gearRuns = SidebarLayoutCounters.gearMenuCount
        let filterLineRuns = SidebarLayoutCounters.filterLineCount
        print("SIDEBAR-CONTROLS changes=\(changes) rowsBuilt=\(SidebarLayoutCounters.rowCount) firstChangeProjectsMenuBody=\(firstChangeMenuRuns) projectsMenuBody=\(projectsMenuRuns) gearBody=\(gearRuns) filterLineBody=\(filterLineRuns) commandsInvalidated=\(commands.count) projectsMenuInvalidated=\(projectsMenu.count) perStep=\(menuRunsPerStep)")
        #expect(changes == 20)
        #expect(SidebarLayoutCounters.rowCount > 0)
        // Over all 21 changes: no gear, filter line or commands work, and the menu's own reads never change.
        #expect(gearRuns == 0)
        #expect(filterLineRuns == 0)
        #expect(commands.count == 0)
        #expect(projectsMenu.count == 0)
        // The twenty after the first run no Projects menu body; the first runs it at most once.
        #expect(projectsMenuRuns == 0)
        #expect(firstChangeMenuRuns <= 1)

        // Hiding a project changes the list's ticks and the filter line: those run, each a bounded number of times.
        SidebarLayoutCounters.projectsMenuCount = 0
        SidebarLayoutCounters.filterLineCount = 0
        if !projectsMenu.armed { track(readProjectsMenu, into: projectsMenu) }
        let invalidatedBefore = projectsMenu.count
        model.hiddenProjects = ["project:project-0"]
        #expect(await eventually { view.layoutSubtreeIfNeeded(); return model.sidebarContent?.hidden.projects == 1 })
        await pump(view, .milliseconds(200))
        print("SIDEBAR-CONTROLS hide projectsMenuBody=\(SidebarLayoutCounters.projectsMenuCount) filterLineBody=\(SidebarLayoutCounters.filterLineCount) projectsMenuInvalidated=\(projectsMenu.count - invalidatedBefore)")
        #expect(SidebarLayoutCounters.projectsMenuCount > 0 && SidebarLayoutCounters.projectsMenuCount <= 4)
        #expect(SidebarLayoutCounters.filterLineCount > 0 && SidebarLayoutCounters.filterLineCount <= 4)
        #expect(projectsMenu.count - invalidatedBefore == 1)
        model.hiddenProjects = []
    }

    /// Each control mounted alone at the sidebar's width, in light and dark: it lays out at a nonzero size and draws
    /// into an offscreen bitmap. The filter line has no height with nothing left out, and has one with a project hidden.
    @Test func eachControlDrawsInLightAndDark() throws {
        let model = try model()
        defer { model.hiddenProjects = [] }
        let shown = model.makeSidebar().hidden
        model.hiddenProjects = ["project:project-0"]
        let oneHidden = model.makeSidebar().hidden
        #expect(oneHidden.projects == 1)

        func draw(_ content: some View, _ scheme: ColorScheme) throws -> NSSize {
            let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless])
            window.isReleasedWhenClosed = false
            defer { window.contentView = nil; window.close() }
            let view = NSHostingView(rootView: content.frame(width: 300).environment(model).environment(\.colorScheme, scheme))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            let size = view.fittingSize
            view.frame = NSRect(origin: .zero, size: NSSize(width: 300, height: max(size.height, 1)))
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return size
        }

        for scheme in [ColorScheme.light, .dark] {
            let gear = try draw(SidebarGearMenu(showSettings: .constant(false), showAddHost: .constant(false)), scheme)
            let projects = try draw(SidebarProjectsMenu(model: model), scheme)
            let lineHidden = try draw(SidebarFilterLine(hidden: oneHidden), scheme)
            let lineNone = try draw(SidebarFilterLine(hidden: shown), scheme)
            print("SIDEBAR-CONTROLS draw scheme=\(scheme) gear=\(gear) projects=\(projects) filterLineHidden=\(lineHidden) filterLineNone=\(lineNone)")
            #expect(gear.width > 0 && gear.height > 0)
            #expect(projects.width > 0 && projects.height > 0)
            #expect(lineHidden.width > 0 && lineHidden.height > 0)
            #expect(lineNone.height == 0)
        }
    }
}
