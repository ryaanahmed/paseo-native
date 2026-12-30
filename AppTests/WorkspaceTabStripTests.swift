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

    @Test func eachWorkshopChatKeepsItsDocumentsAndClosesWithoutArchiving() async throws {
        let (model, host) = await SeatSidebarTests.model()
        let workspace = WorkspaceRef(serverId: host.id, workspaceId: "root")
        let first = AgentRef(serverId: host.id, agentId: "mine")
        let second = AgentRef(serverId: host.id, agentId: "engine")
        let original = host.agents
        #expect(model.tabs(workspace).isEmpty)
        model.openSeatSession(first)
        model.openFile("/plan", line: nil, in: workspace)
        #expect(model.tabs(workspace) == [.agent("mine"), .file("/plan")])
        #expect(model.returnTabForFile("/plan", in: workspace) == .agent("mine"))
        model.openSeatSession(second)
        #expect(model.destination == .agent(second))
        #expect(model.makeTabStrip(workspace).selected == .agent("engine"))
        #expect(model.tabs(workspace) == [.agent("engine"), .file("/plan")])
        model.select(.file("/plan"), in: workspace)
        #expect(model.returnTabForFile("/plan", in: workspace) == .agent("engine"))
        model.closeDocuments(in: workspace)
        #expect(model.destination == .agent(second))
        model.removeTab(.agent("engine"), in: workspace)
        #expect(model.destination == .seats)
        #expect(model.tabs(workspace).isEmpty)
        #expect(model.closingTabs.isEmpty)
        #expect(host.agents == original)

        model.openSeatSession(first)
        model.select(.files, in: workspace)
        model.closeKarkhanaTabs([.files, .agent("mine")], in: workspace)
        #expect(model.destination == .seats)
        #expect(model.tabs(workspace) == [.files])
        #expect(host.agents == original)
    }

    @Test func aLateWorkspaceKeepsTheLinkedOrphanAndDropsHiddenSiblings() throws {
        let model = try model()
        let host = try #require(model.hosts.first)
        let ref = AgentRef(serverId: host.id, agentId: "late")
        model.openSidebarLink(ref)
        #expect(model.resolvedSidebarOpen == nil)
        host.agents["late"] = SeatSidebarTests.session("late", workspace: ws.workspaceId, parent: "missing")
        #expect(model.resolvedSidebarOpen == nil)
        host.workspaces[ws.workspaceId] = SeatSidebarTests.workspace(ws.workspaceId, project: "sa", name: "strengtharchitect")
        model.finishSidebarOpen()
        #expect(model.sidebarTab == .karkhana)
        #expect(model.tabs(ws) == [.agent("late")])
        model.select(.files, in: ws)
        #expect(model.tabs(ws) == [.agent("late"), .files])
        model.removeTab(.agent("late"), in: ws)
        #expect(model.destination == nil)
        #expect(model.tabs(ws) == [.files])

        model.openSidebarLink(AgentRef(serverId: host.id, agentId: "missing"))
        model.destination = .history
        host.agents["missing"] = Self.session("missing", workspace: ws.workspaceId)
        model.finishSidebarOpen()
        #expect(model.destination == .history)
    }

    @Test func mixedWorkspaceAndDraftReplacementRespectChatFocus() throws {
        let model = try model()
        let host = try #require(model.hosts.first)
        host.workspaces[ws.workspaceId] = SeatSidebarTests.workspace(ws.workspaceId, project: "other", name: "other")
        let draft = WorkspaceTab.draft("new")
        model.select(draft, in: ws)
        host.agents["project"] = InboxModelTests.session("project", ["workspaceId": .string(ws.workspaceId), "cwd": "/strengtharchitect"])
        model.removeTab(draft, in: ws, replacement: .agent("project"))
        #expect(model.tabs(ws) == [.agent("project")])
        let ordinary = AgentRef(serverId: host.id, agentId: "p0-w0-s1")
        model.openRow(ordinary)
        #expect(model.destination == .agent(ordinary))
        #expect(!model.tabs(ws).contains(.agent("project")))
        #expect(model.tabs(ws).count == 2)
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
