import AppKit
import Foundation
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// Inbox detail can wait for mail while the sidebar shows known sessions.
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

    private func frame(_ id: String) -> Data {
        Data("""
        {"type":"session","message":{"type":"plugin.rpc.invoke.response","payload":{
          "requestId":"read-\(id)", "output":{"seats":[{"name":"Engine","agentId":"engine"}],
          "conversations":[{"id":"\(id)","seat":"Engine","state":"waiting_on_you"}]}}}}
        """.utf8)
    }

    @Test func savedListIsDisplayOnlyUntilTheFirstLiveAnswer() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = InboxListCache(directory: directory)
        let url = cache.file("offline")
        let inbox = InboxModel(cache: cache)
        inbox.remember(hostId: "offline")
        await inbox.restoreSavedList()
        #expect(!inbox.isShown)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: url)
        await inbox.restoreSavedList()
        #expect(!inbox.isShown)
        #expect(inbox.awaitingFirstList)

        try frame("saved").write(to: url)
        await inbox.restoreSavedList()
        #expect(inbox.showingSavedList)
        #expect(inbox.seatAgentIds == ["engine"])
        #expect(!inbox.awaitingFirstList)
        #expect(inbox.notificationBaseline(for: "offline") == nil)
        await inbox.refresh(target: nil, client: nil)
        await inbox.refresh(target: "offline", client: InboxClient(transport: FakeInboxPlugin([:])))
        #expect(inbox.lastError != nil)
        #expect(inbox.list.conversations.map(\.id) == ["saved"])
        #expect(inbox.notificationBaseline(for: "offline") == nil)

        await inbox.refresh(target: "offline", client: InboxClient(transport: Self.listPlugin()))
        #expect(inbox.lastError == nil)
        #expect(!inbox.showingSavedList)
        #expect(inbox.notificationBaseline(for: "offline")?.conversations.map(\.id) == ["w-1"])
        await inbox.forgetHost("offline").value
        #expect(inbox.rememberedHostId == nil)
        #expect(!inbox.isShown)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aSavedSeatKeepsItsPreviousChatIdsInRegistryOrder() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = InboxListCache(directory: directory)
        let seats: [JSONValue] = [
            ["name": "Engine", "state": "paused", "previousAgentIds": ["z-first", "a-last"]],
            ["name": "App", "agentId": "app"]
        ]
        let served = try #require(InboxServed(token: "saved", rows: [], seats: seats))
        await cache.receive(served, host: "offline")
        await cache.flush()

        let inbox = InboxModel(cache: InboxListCache(directory: directory))
        inbox.remember(hostId: "offline")
        await inbox.restoreSavedList()
        #expect(inbox.showingSavedList)
        #expect(inbox.list.seats.first?.previousAgentIds == ["z-first", "a-last"])
        #expect(inbox.list.seats.last?.previousAgentIds == nil)
        #expect(inbox.previousSeatAgentIds == ["z-first", "a-last"])
    }

    @Test func independentWritesPreserveNamesRawRowsAndTheOlderReader() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = InboxListCache(directory: directory)
        let url = cache.file("host")
        let rows: [JSONValue] = [["id": "x", "state": "closed"], ["id": "future", "state": "unknown"]]
        let a = try #require(InboxServed(token: "a", rows: rows, seats: []))
        let b = try #require(InboxServed(token: "b", rows: rows, seats: []))
        let date = Date(timeIntervalSince1970: 1234567890)
        await cache.receive(a, host: "host")
        await cache.receive(b, host: "host")
        await cache.receive(a, host: "host", readAt: date)
        let disk = InboxListCache(directory: directory)
        #expect(await disk.read("host")?.served.token == "a")
        await cache.flush()
        #expect(await disk.read("host")?.served.token == "b")
        #expect(await disk.read("host")?.served.rows == rows)
        #expect(await disk.read("host", history: true)?.readAt == date)

        // The previous app checks the envelope and reads only the list fields.
        let bytes = try Data(contentsOf: url)
        let frame = try JSONDecoder().decode(JSONValue.self, from: bytes)
        #expect(frame["type"] == "session")
        let output = try #require(frame["message"]?["payload"]?["output"])
        #expect(InboxList(output) == b.list)
        try bytes.write(to: cache.file("other"))
        #expect(await disk.read("other") == nil)

        // Returning to the written recent value must leave pending history intact.
        await cache.receive(b, host: "host", readAt: date)
        await cache.receive(a, host: "host")
        await cache.receive(b, host: "host")
        await cache.flush()
        #expect(await disk.read("host", history: true)?.served.token == "b")
        await cache.receive(a, host: "host")
        await cache.receive(a, host: "host", readAt: date)
        await cache.remove("host")
        await cache.flush()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: cache.file("host", history: true).path))
    }

    @Test func historyRestoresWithoutRecentAndUnnamedChangesKeepSkippedRows() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = InboxListCache(directory: directory)
        let old: JSONValue = ["id": "old", "state": "closed", "seat": "Finished"]
        let first = try #require(InboxServed(token: nil, rows: [old, ["id": "x", "state": "future"]], seats: []))
        let second = try #require(InboxServed(token: nil, rows: [old, ["id": "x", "state": "later"]], seats: []))
        #expect(first.list == second.list)
        await cache.receive(first, host: "host", readAt: Date())
        await cache.receive(second, host: "host", readAt: Date())
        await cache.flush()
        let disk = InboxListCache(directory: directory)
        #expect(await disk.read("host", history: true)?.served.rows == second.rows)
        try Data("invalid".utf8).write(to: cache.file("host"))
        let inbox = InboxModel(cache: disk)
        inbox.remember(hostId: "host")
        await inbox.restoreSavedList()
        #expect(inbox.showingSavedList)
        #expect(inbox.list.conversations.isEmpty)
        #expect(inbox.archive.conversations.map(\.id) == ["old"])
        #expect(inbox.historyNote != nil)
        #expect(inbox.projects.finished.first?.name == "Finished")
    }

    @Test func aLaunchOpensOnTheInbox() {
        let model = AppModel()
        #expect(model.destination == .inbox)
        #expect(!model.inbox.showDone)
        #expect(model.inbox.filter.isEmpty)
        // Before the saved hosts are read the inbox page is empty, never the start page.
        #expect(model.inboxPage == .waiting)
    }

    @Test func theSavedTabDoesNotChooseTheLaunchDetail() {
        let previous = AppDefaults.store.string(forKey: "sidebar.tab")
        defer { AppDefaults.store.set(previous, forKey: "sidebar.tab") }
        let (model, _) = Self.launchModel()
        model.sidebarTab = .sessions
        let restored = AppModel()
        restored.inbox.remember(hostId: "inbox-test")
        #expect(restored.sidebarTab == .sessions)
        #expect(restored.destination == .inbox)
        model.sidebarTab = .karkhana
        #expect(AppModel().sidebarTab == .karkhana)
    }

    @Test func rootChatsShowBeforeTheFirstAnswer() async {
        let (model, host) = Self.launchModel()
        #expect(model.inbox.awaitingFirstList)
        #expect(model.sidebarTab == .karkhana)
        #expect(model.groups.map(\.name) == ["rpecalculator"])
        #expect(model.makeSidebar().groups.first?.agents.map(\.id) == ["started-by-seat", "engine", "mine"])
        #expect(model.inboxPage == .waiting)
        #expect(model.inboxWaitingNote == nil)

        await model.inbox.refresh(target: host.id, client: InboxClient(transport: Self.listPlugin()))
        #expect(!model.inbox.awaitingFirstList)
        #expect(model.inboxPage == .inbox)
        let groups = model.sidebar.groups
        #expect(groups.map(\.holdsSeats) == [false, true])
        #expect(groups[0].agents.map(\.id) == ["started-by-seat", "mine"])
        #expect(groups[1].agents.map(\.id) == ["engine"])

        let (reference, referenceHost) = Self.launchModel()
        reference.inbox.stopAwaitingFirstList()
        await reference.inbox.refresh(target: referenceHost.id, client: InboxClient(transport: Self.listPlugin()))
        #expect(reference.sidebar.groups == groups)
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
        #expect(!paused.groups.isEmpty)
        #expect(paused.orderedSessions.count == 3)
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

    @Test func rendersBothSidebarTabsWithOneDiscussionOpen() async throws {
        let (model, host) = Self.launchModel()
        let plugin = FakeInboxPlugin(["list": [
            "conversations": [["id": "one", "seat": "Engine", "state": "waiting_on_you", "subject": "Review"]],
            "seats": [["name": "Accessory pool redesign", "agentId": "engine"]]
        ]])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        host.agents["mine"] = SeatSidebarTests.session("mine", workspace: "root", title: "Accessory pool design")
        model.openSeatSession(AgentRef(serverId: host.id, agentId: "mine"))
        model.search = "Accessory pool"
        model.hiddenProjects = []
        let ws = WorkspaceRef(serverId: host.id, workspaceId: "root")
        let frame = NSRect(x: 0, y: 0, width: 1120, height: 740)
        let window = offscreenWindow(contentRect: frame, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let view = NSHostingView(rootView: HStack(spacing: 0) {
            SidebarView(showSettings: .constant(false), showAddHost: .constant(false)).frame(width: 320)
            WorkspaceTabsView(host: host, ref: ws)
        }.environment(model))
        view.sizingOptions = []
        window.contentView = view
        view.frame = frame
        for tab in [SidebarTab.karkhana, .sessions] {
            model.sidebarTab = tab
            try await Task.sleep(for: .milliseconds(250))
            view.layoutSubtreeIfNeeded()
            #expect(model.tabs(ws) == [.agent("mine")])
            #expect(model.inbox.waitingCount == 1)
            if tab == .karkhana {
                #expect(model.sidebar.groups.map { $0.rows.count } == [1, 1])
            } else {
                #expect(model.sidebar.groups.map(\.name) == ["rpecalculator"])
            }
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            Attachment.record(png, named: "mac-\(tab.rawValue).png")
        }
    }

    @Test func theMountedSidebarShowsRootChatsWhileWaiting() async throws {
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
        #expect(SidebarLayoutCounters.rowCount > 0)
        #expect(model.sidebar.groups.first?.rows.count == 3)

        await model.inbox.refresh(target: host.id, client: InboxClient(transport: Self.listPlugin()))
        let built = await InboxConversationTests.until {
            view.layoutSubtreeIfNeeded()
            return model.sidebarContent?.groups.last?.agents.first?.id == "engine" && SidebarLayoutCounters.rowCount > 0
        }
        #expect(built)
        #expect(model.sidebar.groups.last?.holdsSeats == true)
    }
}

/// Which notifications show, and which inbox changes are new to him.
@MainActor @Suite struct InboxNotificationTests {
    @Test func iOSShowsOnlyTheInboxAndTheMacShowsEverything() {
        let kinds: [NotificationKind] = [.session, .inbox, .actionFailure, .test]
        #expect(kinds.filter { NotificationFilter.shows($0, onIOS: true) } == [.inbox])
        #expect(kinds.allSatisfy { NotificationFilter.shows($0, onIOS: false) })
        // This suite runs on the Mac, whose notifications are as they were.
        #expect(kinds.allSatisfy { NotificationFilter.shows($0) })
        #expect(NotificationFilter.kind(of: ["kind": "inbox"]) == .inbox)
        // A notification from before kinds existed, or from elsewhere, counts as a session's.
        #expect(NotificationFilter.kind(of: ["serverId": "s", "agentId": "a"]) == .session)
        #expect(NotificationFilter.kind(of: ["kind": "unknown"]) == .session)
    }

    @Test func aNewMessageOrCardForHimIsNewAndNothingElseIs() {
        func list(_ conversations: [InboxConversation]) -> InboxList { InboxList(conversations: conversations) }
        func card(to: String, updated: String = "2026-12-03T14:16:00Z") -> InboxConversation {
            InboxConversation(.object(["id": .string("card-" + to), "kind": "card", "subject": "Pick", "seat": "App",
                                       "state": "waiting_on_you", "to": .string(to), "updatedAt": .string(updated)]))!
        }
        let seen = InboxModelTests.conversation("seen", "waiting_on_you")
        let previous = list([seen, InboxModelTests.conversation("answered", "waiting_on_seat"),
                             InboxModelTests.conversation("closed", "closed"), card(to: "ryaan")])

        // Nothing changed: nothing is new.
        #expect(InboxModel.newlyWaiting(previous, since: previous).isEmpty)

        let fresh = list([
            seen,
            // A seat replied to mail he had answered.
            InboxModelTests.conversation("answered", "waiting_on_you", updated: "2026-12-03T15:00:00Z"),
            InboxModelTests.conversation("closed", "closed", updated: "2026-12-03T15:00:00Z"),
            // A second message in a card already waiting on him.
            card(to: "ryaan", updated: "2026-12-03T15:01:00Z"),
            card(to: "hanley"),
            card(to: "both"),
            InboxModelTests.conversation("new-mail", "waiting_on_you"),
            InboxModelTests.conversation("new-to-seat", "waiting_on_seat"),
        ])
        #expect(InboxModel.newlyWaiting(fresh, since: previous).map(\.id) == ["answered", "card-ryaan", "card-both", "new-mail"])
    }
}
