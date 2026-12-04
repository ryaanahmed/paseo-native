import AppKit
import Observation
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// A workspace's tab strip is derived in the store once per change, and its view only looks it up.
@Suite(.serialized) @MainActor struct WorkspaceTabStripTests {
    private let ws = WorkspaceRef(serverId: "sidebar-test", workspaceId: "p0-w0")

    private func model() throws -> AppModel {
        let model = try SidebarTestFixture.model(projects: 1)
        model.tabState = [:]
        return model
    }

    private static func session(_ id: String, workspace: String, title: String = "新会话", time: Double = 9000) -> Agent {
        Agent(["id": .string(id), "workspaceId": .string(workspace), "cwd": "/test/project-0", "title": .string(title),
               "status": "idle", "createdAt": .string(Date(timeIntervalSince1970: time).ISO8601Format())])!
    }

    @Test func theStripHoldsTheTabsAndTheOneInFront() throws {
        let model = try model()
        model.openFile("/a.swift", line: nil, in: ws)
        model.select(.agent("p0-w0-s1"), in: ws)
        let strip = model.makeTabStrip(ws)
        #expect(strip.tabs == model.tabs(ws))
        #expect(strip.tabs == [.agent("p0-w0-s0"), .agent("p0-w0-s1"), .file("/a.swift")])
        #expect(strip.selected == model.selectedTab(ws))
        #expect(strip.selected == .agent("p0-w0-s1"))
        // Read without a view following it, the strip is made as it is read.
        #expect(model.tabStrips[ws] == nil)
        #expect(model.tabStrip(ws) == strip)
    }

    @Test func theStripFollowsChangesAndASessionElsewhereRedrawsNothing() async throws {
        let model = try model()
        let host = try #require(model.hosts.first)
        let view = Task { await model.followTabStrip(ws) }
        defer { view.cancel() }
        #expect(await eventually { model.tabStrips[ws] == model.makeTabStrip(ws) })

        // A session in another workspace of the same host changes: the strip is derived again and is the same.
        nonisolated(unsafe) var redrawn = false
        withObservationTracking { _ = model.tabStrip(ws) } onChange: { redrawn = true }
        host.agents["p0-w3-s0"] = Self.session("p0-w3-s0", workspace: "p0-w3", title: "renamed", time: 30)
        host.agents["elsewhere"] = Self.session("elsewhere", workspace: "p0-w5")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!redrawn)

        // A new session in this workspace gets a tab; choosing a tab moves the selection.
        host.agents["new"] = Self.session("new", workspace: "p0-w0")
        #expect(await eventually { model.tabStrips[ws]?.tabs.last == .agent("new") })
        model.select(.files, in: ws)
        #expect(await eventually { model.tabStrips[ws]?.selected == .files })
        #expect(model.tabStrips[ws] == model.makeTabStrip(ws))

        // With no view showing the workspace, nothing keeps its strip.
        view.cancel()
        #expect(await eventually { model.tabStrips[ws] == nil })
    }

    /// Choosing a tab updates the strip and the sidebar in the same change, so the window draws once with both.
    @Test func aSelectionUpdatesTheStripAndTheSidebarAtOnce() async throws {
        let model = try model()
        let strip = Task { await model.followTabStrip(ws) }
        let sidebar = Task { await model.runSidebar() }
        defer { strip.cancel(); sidebar.cancel() }
        #expect(await eventually { model.tabStrips[ws] != nil && model.sidebarContent != nil })
        func shownSession() -> String? {
            model.sidebarContent?.groups.flatMap(\.rows).first { $0.agent.workspaceId == "p0-w0" }?.agent.id
        }

        model.select(.agent("p0-w0-s0"), in: ws)
        #expect(model.tabStrips[ws]?.selected == .agent("p0-w0-s0"))
        #expect(shownSession() == "p0-w0-s0")
        model.select(.agent("p0-w0-s1"), in: ws)
        #expect(model.tabStrips[ws]?.selected == .agent("p0-w0-s1"))
        #expect(shownSession() == "p0-w0-s1")
        model.open(AgentRef(serverId: "sidebar-test", agentId: "p0-w0-s0"))
        #expect(model.tabStrips[ws]?.selected == .agent("p0-w0-s0"))
        #expect(shownSession() == "p0-w0-s0")
        #expect(model.tabStrips[ws] == model.makeTabStrip(ws))
        #expect(model.sidebarContent == model.makeSidebar())
    }

    @Test func twoViewsOfOneWorkspaceShareItsStripUntilTheLastLeaves() async throws {
        let model = try model()
        let first = Task { await model.followTabStrip(ws) }
        let second = Task { await model.followTabStrip(ws) }
        defer { first.cancel(); second.cancel() }
        #expect(await eventually { model.tabStrips[ws] != nil })
        first.cancel()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(model.tabStrips[ws] != nil)
        second.cancel()
        #expect(await eventually { model.tabStrips[ws] == nil })
    }

    /// Mounted offscreen: once its task keeps the strip, the workspace view's body does not run again for a
    /// session in another workspace on the same host, and does when its own workspace gains a session.
    @Test func theWorkspaceBodyDoesNotRunForASessionElsewhere() async throws {
        let model = try model()
        let host = try #require(model.hosts.first)
        model.select(.files, in: ws)
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close(); DailyUseBodyCounters.counts = nil }
        let view = NSHostingView(rootView: WorkspaceTabsView(host: host, ref: ws).environment(model))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        func pump(_ duration: Duration) async {
            let deadline = ContinuousClock.now.advanced(by: duration)
            repeat {
                view.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
        }
        #expect(await eventually { view.layoutSubtreeIfNeeded(); return model.tabStrips[ws] != nil })
        // The view's `@AppStorage` values redraw it when the debounced navigation save writes defaults; write it now.
        model.flushNavigation()
        await pump(.milliseconds(200))

        DailyUseBodyCounters.counts = .init()
        host.agents["p0-w3-s0"] = Self.session("p0-w3-s0", workspace: "p0-w3", title: "renamed", time: 30)
        host.agents["elsewhere"] = Self.session("elsewhere", workspace: "p0-w5")
        await pump(.milliseconds(300))
        #expect(DailyUseBodyCounters.counts?.workspace == 0)

        host.agents["new"] = Self.session("new", workspace: "p0-w0")
        await pump(.milliseconds(300))
        #expect((DailyUseBodyCounters.counts?.workspace ?? 0) > 0)
    }
}
