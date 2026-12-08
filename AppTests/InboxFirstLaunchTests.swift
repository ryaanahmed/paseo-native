import AppKit
import Foundation
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// What the window shows from launch until the inbox's first answer: the inbox page, quiet, and a sidebar that
/// draws its final groups or nothing.
@MainActor @Suite(.serialized) struct InboxFirstLaunchTests {
    /// The seats' host as the sidebar tests build it: the seat Engine, his own session, a session a seat started in
    /// a lane, and another project. Nothing has been read from the inbox yet.
    static func launchModel(paused: Bool = false) -> (AppModel, HostStore) {
        let host = HostStore(offer: .direct(serverId: "inbox-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "test", clientId: "test", appVersion: "test", automaticConnectionPaused: paused)
        host.workspaces["root"] = SeatSidebarTests.workspace("root", project: "sa", name: "strengtharchitect")
        host.workspaces["lane"] = SeatSidebarTests.workspace("lane", project: "sa", name: "strengtharchitect")
        host.workspaces["calc"] = SeatSidebarTests.workspace("calc", project: "rpe", name: "rpecalculator")
        host.agents["engine"] = SeatSidebarTests.session("engine", workspace: "root", minute: 50)
        host.agents["mine"] = SeatSidebarTests.session("mine", workspace: "root", minute: 10)
        host.agents["started-by-seat"] = SeatSidebarTests.session("started-by-seat", workspace: "lane", parent: "gone", minute: 55)
        host.agents["calc"] = SeatSidebarTests.session("calc", workspace: "calc", minute: 30)
        host.projects["sa"] = Project(["projectId": "sa", "projectDisplayName": "strengtharchitect"])!
        let model = AppModel(testHosts: [host])
        model.hostFilter = nil
        model.grouping = .project
        model.sort = .updated
        model.projectAliases = [:]
        model.search = ""
        model.labelFilter = []
        // What the launch reads from defaults: the inbox was read from this host before.
        model.inbox.remember(hostId: host.id)
        return (model, host)
    }

    static func listPlugin() -> FakeInboxPlugin {
        FakeInboxPlugin(["list": InboxModelTests.listJSON([("w-1", "waiting_on_you")])])
    }

    @Test func aLaunchOpensOnTheInbox() {
        let model = AppModel()
        #expect(model.destination == .inbox)
        // Before the saved hosts are read the inbox page is empty, never the start page.
        #expect(model.inboxPage == .waiting)
    }

    /// The seats' sessions never show ungrouped: until the inbox answers the sidebar has no group, and its first
    /// groups are the ones it keeps.
    @Test func theSidebarDrawsNothingUntilTheInboxAnswersThenItsFinalGroups() async {
        let (model, host) = Self.launchModel()
        #expect(model.inbox.awaitingFirstList)
        #expect(model.groups.isEmpty)
        #expect(model.makeSidebar().groups.isEmpty)
        #expect(model.inboxPage == .waiting)
        #expect(model.inboxWaitingNote == nil)

        await model.inbox.refresh(target: host.id, client: InboxClient(transport: Self.listPlugin()))
        #expect(!model.inbox.awaitingFirstList)
        #expect(model.inboxPage == .inbox)
        let groups = model.groups
        #expect(groups.map(\.name) == ["strengtharchitect", "rpecalculator"])
        #expect(groups.map(\.holdsSeats) == [true, false])
        #expect(groups[0].rows.map(\.agent.id) == ["mine"])

        // The same groups a model that never waited derives once the inbox is read.
        let (reference, referenceHost) = Self.launchModel()
        reference.inbox.stopAwaitingFirstList()
        await reference.inbox.refresh(target: referenceHost.id, client: InboxClient(transport: Self.listPlugin()))
        #expect(reference.groups == groups)
    }

    /// A remembered host whose plugin is gone: the failed call ends the wait, the sessions show as they are, and the
    /// inbox page says why it is empty.
    @Test func aFailedFirstCallEndsTheWait() async {
        let (model, host) = Self.launchModel()
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: FakeInboxPlugin([:])))
        #expect(!model.inbox.awaitingFirstList)
        #expect(!model.inbox.isShown)
        #expect(!model.groups.isEmpty)
        #expect(model.inboxPage == .waiting)
        #expect(model.inboxWaitingNote != nil)
    }

    /// A remembered host that is not trying to connect, or is no longer saved, does not hold the sidebar back.
    @Test func theWaitEndsWhenTheRememberedHostCannotAnswer() async {
        let (paused, host) = Self.launchModel(paused: true)
        #expect(paused.groups.isEmpty)
        await paused.pollInbox()
        #expect(!paused.inbox.awaitingFirstList)
        #expect(!paused.groups.isEmpty)
        #expect(paused.inboxWaitingNote?.hasPrefix(host.label) == true)

        let (model, _) = Self.launchModel()
        model.inbox.remember(hostId: "removed-host")
        await model.pollInbox()
        #expect(!model.inbox.awaitingFirstList)
        #expect(!model.groups.isEmpty)

        // A host still trying keeps the wait.
        let (connecting, _) = Self.launchModel()
        await connecting.pollInbox()
        #expect(connecting.inbox.awaitingFirstList)
    }

    /// With nothing remembered, as on a device that never read the inbox, nothing waits and the page is the start page.
    @Test func withoutARememberedInboxNothingWaits() {
        let (model, _) = Self.launchModel()
        model.inbox.remember(hostId: nil)
        #expect(!model.groups.isEmpty)
        #expect(model.inboxPage == .startPage)
    }

    /// The real sidebar in a window: no group or row is built while the inbox is awaited; its first build has the
    /// seats' project leading.
    @Test func theMountedSidebarBuildsNoRowUntilTheInboxAnswers() async throws {
        let (model, host) = Self.launchModel()
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 800), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: SidebarView(showSettings: .constant(false), showAddHost: .constant(false))
            .environment(model))
        view.sizingOptions = []
        defer {
            window.contentView = nil
            window.close()
        }
        SidebarLayoutCounters.groupCount = 0
        SidebarLayoutCounters.rowCount = 0
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 800)
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(20))
            view.layoutSubtreeIfNeeded()
        }
        #expect(SidebarLayoutCounters.groupCount == 0)
        #expect(SidebarLayoutCounters.rowCount == 0)

        await model.inbox.refresh(target: host.id, client: InboxClient(transport: Self.listPlugin()))
        let built = await InboxConversationTests.until {
            view.layoutSubtreeIfNeeded()
            return SidebarLayoutCounters.groupCount > 0 && SidebarLayoutCounters.rowCount > 0
        }
        #expect(built)
        #expect(model.sidebar.groups.first?.holdsSeats == true)
    }
}
