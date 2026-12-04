import AppKit
import Observation
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The sidebar's groups and lookups are derived in the store once per change of the sessions, and the sidebar's
/// `body` only looks things up in them.
@Suite(.serialized) @MainActor struct SidebarDerivationTests {
    /// A worker under the first workspace's first session: the sidebar lists no row for it, and its parent's
    /// second line counts child summaries, not this record.
    static func worker(title: String) -> Agent {
        Agent(["id": "worker", "workspaceId": "p0-w0", "cwd": "/test/project-0", "title": .string(title), "status": "running",
               "labels": ["paseo.parent-agent-id": "p0-w0-s0"]])!
    }

    @Test func theContentHoldsEachDerivedValue() throws {
        let model = try SidebarTestFixture.model(projects: 3)
        let host = try #require(model.hosts.first)
        host.agents["asks"] = Agent(["id": "asks", "workspaceId": "p1-w2", "cwd": "/test/project-1", "status": "idle",
                                     "requiresAttention": .bool(true), "attentionReason": "completed",
                                     "createdAt": .string(Date(timeIntervalSince1970: 5000).ISO8601Format())])
        host.childSummaries["c"] = ChildSessionSummary(id: "c", parentAgentId: "p2-w0-s0", status: .running, bucket: .running)
        let content = model.makeSidebar()
        #expect(content.groups == model.groups)
        #expect(content.groups.count == 3)
        #expect(content.autoAliases == model.autoProjectAliases)
        #expect(content.workspaceSessions == model.sidebarSessionIndex())
        #expect(content.workspaceSessions[host.id + "|p1-w2"]?.map(\.id) == ["p1-w2-s0", "p1-w2-s1", "asks"])
        #expect(content.activities == model.sidebarActivityIndex())
        #expect(content.activities[host.id + "|p2-w0-s0"]?.workers.working == 1)
        #expect(content.unread == model.sidebarUnreadIndex())
        #expect(content.unread[host.id + ":p1-w2"] == [AgentRef(serverId: host.id, agentId: "asks")])
        // Read without a sidebar keeping it, the content is made as it is read.
        #expect(model.sidebarContent == nil)
        #expect(model.sidebar == content)
    }

    @Test func theContentFollowsChangesAndAnUnlistedSessionRedrawsNothing() async throws {
        let model = try SidebarTestFixture.model(projects: 2)
        let host = try #require(model.hosts.first)
        host.agents["worker"] = Self.worker(title: "first")
        let sidebar = Task { await model.runSidebar() }
        defer { sidebar.cancel() }
        #expect(await eventually { model.sidebarContent == model.makeSidebar() })

        // A worker the sidebar does not list changes: the derivation runs again and finds nothing to redraw.
        nonisolated(unsafe) var redrawn = false
        withObservationTracking { _ = model.sidebar } onChange: { redrawn = true }
        host.agents["worker"] = Self.worker(title: "second")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!redrawn)

        // A new session in a listed workspace shows.
        host.agents["new"] = Agent(["id": "new", "workspaceId": "p1-w0", "cwd": "/test/project-1", "status": "running",
                                    "createdAt": .string(Date(timeIntervalSince1970: 9000).ISO8601Format())])
        #expect(await eventually { model.sidebarContent?.workspaceSessions[host.id + "|p1-w0"]?.contains { $0.id == "new" } == true })

        // With no sidebar on screen, nothing keeps it.
        sidebar.cancel()
        #expect(await eventually { model.sidebarContent == nil })
    }

    /// Mounted offscreen: once its task keeps the content, the sidebar's group headers and rows are not built
    /// again for an update to a session it does not show, and are for one it does.
    @Test func theSidebarBodyDoesNotRunForAnUnlistedSession() async throws {
        let model = try SidebarTestFixture.model(projects: 6)
        let host = try #require(model.hosts.first)
        host.agents["worker"] = Self.worker(title: "first")
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 800), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let view = NSHostingView(rootView: SidebarView(showSettings: .constant(false), showAddHost: .constant(false))
            .environment(model))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 800)
        func pump(_ duration: Duration) async {
            let deadline = ContinuousClock.now.advanced(by: duration)
            repeat {
                view.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
        }
        #expect(await eventually { view.layoutSubtreeIfNeeded(); return model.sidebarContent != nil })
        await pump(.milliseconds(200))

        SidebarLayoutCounters.groupCount = 0
        SidebarLayoutCounters.rowCount = 0
        host.agents["worker"] = Self.worker(title: "second")
        await pump(.milliseconds(300))
        #expect(SidebarLayoutCounters.groupCount == 0)
        #expect(SidebarLayoutCounters.rowCount == 0)

        // The newest project's first session starts running: its row's status changes, so the sidebar redraws.
        var raw = try #require(host.agents["p5-w7-s1"]?.raw.objectValue)
        raw["status"] = "running"
        host.agents["p5-w7-s1"] = Agent(.object(raw))
        await pump(.milliseconds(300))
        #expect(SidebarLayoutCounters.rowCount > 0)
    }
}
