#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// File paths in a message's text, found when the message is parsed.
@Suite struct InboxFileLinkTests {
    /// The `paseo-file:` links in a message's parsed text, with the text each covers.
    static func links(_ text: String) -> [(text: String, path: String, line: Int?)] {
        let message = InboxMessage(.object(["id": "m-1", "from": "Tooling", "text": .string(text)]))!
        let parsed = inboxMessageText([message])["m-1"]!
        return parsed.runs.compactMap { run in
            guard let url = run.link, let (path, line) = FileLink.parse(url) else { return nil }
            return (String(parsed[run.range].characters), path, line)
        }
    }

    @Test func anAbsolutePathOnItsOwnLineIsALink() {
        let found = Self.links("Findings are in\n/home/ryaan/dev/strengtharchitect/runs/seat-health/Engine-1/findings.md\nRead them first.")
        #expect(found.count == 1)
        #expect(found.first?.path == "/home/ryaan/dev/strengtharchitect/runs/seat-health/Engine-1/findings.md")
        #expect(found.first?.text == "/home/ryaan/dev/strengtharchitect/runs/seat-health/Engine-1/findings.md")
    }

    @Test func aPathInBackticksIsALinkWithItsLine() {
        let found = Self.links("The cap is set in `App/Sources/AppModel/InboxModel.swift:219` now.")
        #expect(found.count == 1)
        #expect(found.first?.path == "App/Sources/AppModel/InboxModel.swift")
        #expect(found.first?.line == 219)
    }

    @Test func aMarkdownLinkToAPathIsALink() {
        let found = Self.links("See [the plan](/home/ryaan/dev/strengtharchitect/docs/plans/tooling-decision-inbox.md) for the rows.")
        #expect(found.count == 1)
        #expect(found.first?.text == "the plan")
        #expect(found.first?.path == "/home/ryaan/dev/strengtharchitect/docs/plans/tooling-decision-inbox.md")
    }

    @Test func prosePunctuationAndWebAddressesAreNotPaths() {
        // A full stop after a path ends the sentence.
        #expect(Self.links("Read /tmp/notes.md.").map(\.path) == ["/tmp/notes.md"])
        // A path in a web address, a relative path in prose, a directory and a command stay text.
        #expect(Self.links("https://example.com/docs/a.md").isEmpty)
        #expect(Self.links("the and/or case in docs/a.md").isEmpty)
        #expect(Self.links("in /home/ryaan/dev today").isEmpty)
        #expect(Self.links("run `/compact` first").isEmpty)
    }
}

@MainActor @Suite struct InboxConversationTests {
    static func host() -> HostStore {
        HostStore(offer: .direct(serverId: "inbox-test", endpoint: "localhost:1", useTls: false, password: nil),
                  label: "test", clientId: "test", appVersion: "test")
    }

    static func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<150 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test func theGroupsFollowSessionsAndTheListWhileTheInboxIsShown() async throws {
        let host = Self.host()
        host.agents["engine"] = InboxModelTests.session("engine", ["status": "running"])
        let model = AppModel(testHosts: [host])
        let opened: JSONValue = ["id": "w-1", "kind": "mail", "subject": "s", "seat": "Engine", "state": "waiting_on_seat"]
        let plugin = FakeInboxPlugin(["list": InboxModelTests.listJSON([("w-1", "waiting_on_seat")]), "get": opened])
        let client = InboxClient(transport: plugin)
        await model.inbox.refresh(target: host.id, client: client)
        await model.inbox.select("w-1", client: client)
        let following = Task { await model.followInboxGroups() }
        defer { following.cancel() }

        // The first derivation: the conversation waits on a seat, so it is in Archive, and the open conversation's
        // seat is mid-turn.
        #expect(await Self.until { model.inboxGroups.archive.map(\.id) == ["w-1"] })
        #expect(model.inboxGroups.seatStatuses["w-1"] == .midTurn)

        // A session asking a question appears under "Waiting on you"; the seat's turn ending shows as idle.
        let question: JSONValue = ["id": "q1", "kind": "question", "title": "Pick one"]
        host.agents["asker"] = InboxModelTests.session("asker", ["pendingPermissions": [question]])
        #expect(await Self.until { model.inboxGroups.prompts.map(\.ref.agentId) == ["asker"] })
        host.agents["engine"] = InboxModelTests.session("engine", ["status": "idle"])
        #expect(await Self.until { model.inboxGroups.seatStatuses["w-1"] == .idle })

        // Once the inbox goes, the groups stop following.
        following.cancel()
        try? await Task.sleep(for: .milliseconds(50))
        host.agents["asker"] = InboxModelTests.session("asker")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(model.inboxGroups.prompts.map(\.ref.agentId) == ["asker"])
    }

    @Test func onlyHisScrollingChangesWhetherTheConversationFollows() {
        let bottom = InboxScrollGeometry(offset: 1360, height: 2000, viewport: 640)
        let up = InboxScrollGeometry(offset: 900, height: 2000, viewport: 640)
        let grown = InboxScrollGeometry(offset: 1360, height: 2400, viewport: 640)
        #expect(bottom.nearBottom)
        #expect(!up.nearBottom)
        // He scrolls up with the trackpad, then back down with the wheel, which has no gesture phase.
        #expect(!InboxScrollGeometry.following(after: bottom, up, was: true, phase: .interacting, positionedByUser: true))
        #expect(InboxScrollGeometry.following(after: up, bottom, was: false, phase: .idle, positionedByUser: true))
        // A message arriving grows the content under him: that is not his choice either way.
        #expect(InboxScrollGeometry.following(after: bottom, grown, was: true, phase: .idle, positionedByUser: true))
        #expect(!InboxScrollGeometry.following(after: up, grown, was: false, phase: .idle, positionedByUser: true))
        // A scroll the app made is not his.
        #expect(InboxScrollGeometry.following(after: bottom, up, was: true, phase: .idle, positionedByUser: false))
    }

    /// The geometry callback only records what his scrolling decided; the follow task takes it once, after he
    /// stops. Content growing under him decides nothing, and a decision he undoes before it is taken is dropped.
    @Test func theTrackerKeepsHisDecisionUntilItIsTaken() {
        let bottom = InboxScrollGeometry(offset: 1360, height: 2000, viewport: 640)
        let up = InboxScrollGeometry(offset: 900, height: 2000, viewport: 640)
        let grown = InboxScrollGeometry(offset: 1360, height: 2400, viewport: 640)
        let tracker = InboxFollowTracker()

        // He scrolls up with the trackpad: following stays on until the task takes his decision.
        tracker.phase = .interacting
        tracker.note(bottom, up, following: true, positionedByUser: true)
        #expect(tracker.decided == false)
        tracker.phase = .idle
        #expect(tracker.take(following: true) == false)
        #expect(tracker.take(following: false) == nil)

        // A message arriving while he is up decides nothing.
        tracker.note(up, InboxScrollGeometry(offset: 900, height: 2400, viewport: 640), following: false, positionedByUser: true)
        #expect(tracker.decided == nil)

        // He scrolls up and back down with the wheel before the task runs: nothing to take.
        tracker.note(bottom, up, following: true, positionedByUser: true)
        tracker.note(up, bottom, following: true, positionedByUser: true)
        #expect(tracker.take(following: true) == nil)

        // Content growing while he follows, and a scroll the app made, decide nothing either.
        tracker.note(bottom, grown, following: true, positionedByUser: true)
        tracker.note(bottom, up, following: true, positionedByUser: false)
        #expect(tracker.take(following: true) == nil)
        #expect(tracker.geometryChanges == 6)
    }

    /// A conversation as long as his with Tooling: forty messages, many of them long, from both sides. It lays
    /// out in the real views and opens at its newest message, and a message from the poll keeps it there.
    @Test func aLongConversationLaysOutAtItsNewestMessage() async throws {
        let model = AppModel(testHosts: [])
        model.inbox.drafts.setReply("", for: "w-9")
        func conversation(_ count: Int) -> JSONValue {
            let messages: [JSONValue] = (1...count).map { i in
                let words = String(repeating: "The plan row needs another look before it lands. ", count: (i * 7) % 24 + 1)
                return .object(["id": .string("m-\(i)"), "from": .string(i % 3 == 0 ? "ryaan" : "Tooling"),
                                "at": "2026-12-04T09:00:00Z", "text": .string(words + "\n/home/ryaan/dev/x/findings-\(i).md")])
            }
            return .object(["id": "w-9", "kind": "mail", "subject": "The decision inbox", "seat": "Tooling",
                            "state": "waiting_on_you", "updatedAt": .string("2026-12-04T09:\(String(format: "%02d", count)):00Z"),
                            "messages": .array(messages)])
        }
        let plugin = FakeInboxPlugin(["get": conversation(40), "list": InboxModelTests.listJSON([])])
        await model.inbox.refresh(target: "winbox", client: InboxClient(transport: plugin))
        await model.inbox.select("w-9", client: InboxClient(transport: plugin))
        #expect(model.inbox.open?.messages.count == 40)

        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: InboxView(model: model).environment(model).frame(width: 1100, height: 700))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 1100, height: 700)
        defer { window.contentView = nil; window.close() }

        // Each layout returns: a pass that never ended would hang here.
        let started = Date()
        for _ in 0..<20 {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(Date().timeIntervalSince(started) < 10)
        let scroll = try #require(Self.scrollViews(in: view).max { $0.documentView?.frame.height ?? 0 < $1.documentView?.frame.height ?? 0 })
        func atBottom() -> Bool {
            let visible = scroll.documentVisibleRect
            let height = scroll.documentView?.frame.height ?? 0
            return height - visible.maxY < 32
        }
        #expect(await Self.until(atBottom), "\(scroll.documentVisibleRect) of \(String(describing: scroll.documentView?.frame))")

        // The poll brings a long reply while he is at the bottom.
        let later = FakeInboxPlugin(["get": conversation(41), "list": InboxModelTests.listJSON([])])
        await model.inbox.select("w-9", client: InboxClient(transport: later))
        #expect(model.inbox.open?.messages.count == 41)
        for _ in 0..<20 {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(await Self.until(atBottom), "\(scroll.documentVisibleRect) of \(String(describing: scroll.documentView?.frame))")
    }

    static func scrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scroll = view as? NSScrollView { found.append(scroll) }
        for sub in view.subviews { found += scrollViews(in: sub) }
        return found
    }
}
#endif
