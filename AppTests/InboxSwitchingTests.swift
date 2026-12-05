#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// A daemon stand-in that returns each conversation by id after the delay the test sets, as the plugin's `get`
/// answers a moment after he picks a conversation.
actor SwitchingInboxPlugin: InboxTransport {
    private var conversations: [String: JSONValue]
    private var delay: Duration = .zero

    init(_ conversations: [String: JSONValue]) { self.conversations = conversations }

    func setDelay(_ value: Duration) { delay = value }
    func setConversation(_ id: String, _ value: JSONValue) { conversations[id] = value }

    func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue {
        switch method {
        case "list":
            return .object(["conversations": .array(conversations.values.map { c in
                .object(["id": c["id"]!, "kind": "mail", "subject": c["subject"]!, "seat": "Tooling",
                         "state": "waiting_on_you", "updatedAt": c["updatedAt"]!])
            }), "seats": [["name": "Tooling", "agentId": "tooling"]]])
        case "get":
            if delay > .zero { try await Task.sleep(for: delay) }
            guard let id = input["id"]?.stringValue, let c = conversations[id] else {
                throw HostStore.ActionError.rejected("no conversation")
            }
            return c
        default:
            throw HostStore.ActionError.rejected("no method " + method)
        }
    }
}

/// Switching between inbox conversations in the real views, offscreen: each opening shows rows and the newest
/// message, however long the conversation and however late its messages arrive.
@MainActor @Suite(.serialized) struct InboxSwitchingTests {
    /// A message of the kind `i` picks: a long Markdown report with files, a short note of his, or a paragraph.
    static func message(_ prefix: String, _ i: Int) -> JSONValue {
        let text: String
        var files: [JSONValue] = []
        if i % 5 == 0 {
            var lines = ["## Findings \(i)", "", "The run finished. **What changed:**", ""]
            for k in 1...(8 + i % 9) {
                lines.append("- Item \(k): the follow modifier no longer scrolls from its geometry callback, and the `revision` key restarts the task.")
            }
            lines += ["", "```swift", "let scroll = position.scrollTo(id: bottomID, anchor: .bottom)", "for check in 0..<12 { }", "```", ""]
            lines.append(String(repeating: "A longer paragraph of explanation that wraps over several lines in the column. ", count: 6 + i % 7))
            text = lines.joined(separator: "\n")
            files = ["/home/ryaan/dev/strengtharchitect/runs/x/handoff-\(i).md", "App/Sources/UI/InboxView.swift"].map { .string($0) }
        } else if i % 3 == 0 {
            text = "Go ahead with \(i)."
        } else {
            text = String(repeating: "The plan row needs another look before it lands. ", count: (i * 7) % 24 + 1)
        }
        return .object(["id": .string("\(prefix)-m-\(i)"), "from": .string(i % 3 == 0 ? "ryaan" : "Tooling"),
                        "at": "2026-12-04T09:00:00Z", "text": .string(text), "files": .array(files)])
    }

    static func conversation(_ id: String, count: Int, subject: String) -> JSONValue {
        .object(["id": .string(id), "kind": "mail", "subject": .string(subject), "seat": "Tooling",
                 "state": "waiting_on_you", "updatedAt": .string("2026-12-04T10:\(String(format: "%02d", count % 60)):00Z"),
                 "messages": .array((1...count).map { message(id, $0) })])
    }

    /// The conversation's scroll view: the tallest one, as the reply box's is at most 200 points.
    static func conversationScroll(in view: NSView) -> NSScrollView? {
        InboxConversationTests.scrollViews(in: view).max { $0.frame.height < $1.frame.height }
    }

    /// What a failed opening looked like, or nil when rows show and the newest message's bottom is in view.
    static func blankness(newest: String, viewport: CGFloat) -> String? {
        let frames = InboxRowProbe.frames
        let visible = frames.filter { $0.value.maxY > 0 && $0.value.minY < viewport }
        guard let last = frames[newest] else {
            return "newest not mounted; \(frames.count) mounted, \(visible.count) visible, viewport \(viewport)"
        }
        guard !visible.isEmpty, last.maxY > 0, last.maxY <= viewport + 1 else {
            return "newest at \(last), \(frames.count) mounted, \(visible.count) visible, viewport \(viewport)"
        }
        return nil
    }

    @MainActor struct Harness {
        let model: AppModel
        let plugin: SwitchingInboxPlugin
        let window: NSWindow
        let view: NSView

        var client: InboxClient { InboxClient(transport: plugin) }

        func pump(for duration: Duration) async {
            let end = ContinuousClock.now.advanced(by: duration)
            repeat {
                view.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(8))
            } while ContinuousClock.now < end
        }

        /// Selects `id` with its messages arriving `delay` later, as a click on its row does, and waits up to two
        /// seconds for the newest message to show. Returns what was wrong if it never did.
        func open(_ id: String, newest: String, delay: Duration) async -> String? {
            InboxRowProbe.frames = [:]
            await plugin.setDelay(delay)
            let client = self.client
            let model = self.model
            let selecting = Task { await model.inbox.select(id, client: client) }
            while model.inbox.open?.id != id {
                view.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(8))
            }
            await selecting.value
            return await settled(newest: newest)
        }

        /// Waits up to two seconds for the newest message to show, then checks it still does a moment later.
        func settled(newest: String) async -> String? {
            var problem: String? = "never laid out"
            let end = ContinuousClock.now.advanced(by: .seconds(2))
            repeat {
                view.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
                problem = check(newest: newest)
            } while problem != nil && ContinuousClock.now < end
            if problem != nil { return problem }
            await pump(for: .milliseconds(300))
            return check(newest: newest)
        }

        func check(newest: String) -> String? {
            guard let viewport = InboxSwitchingTests.conversationScroll(in: view)?.contentView.bounds.height else {
                return "no scroll view"
            }
            return InboxSwitchingTests.blankness(newest: newest, viewport: viewport)
        }
    }

    static func harness(_ conversations: [String: JSONValue], size: NSSize = NSSize(width: 1100, height: 760)) async -> Harness {
        let model = AppModel(testHosts: [])
        let plugin = SwitchingInboxPlugin(conversations)
        await model.inbox.refresh(target: "winbox", client: InboxClient(transport: plugin))
        let window = offscreenWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: InboxView(model: model).environment(model).frame(width: size.width, height: size.height))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(origin: .zero, size: size)
        return Harness(model: model, plugin: plugin, window: window, view: view)
    }

    /// His longest conversation is about 80 messages, several of them long Markdown with files. Picking one
    /// conversation after another, with the messages arriving a moment after the click, shows rows and the newest
    /// message's bottom every time, with one scroll per opening. Before the newest messages were laid out in full,
    /// several of these openings came to rest on a blank pane or part way up, and stayed there.
    @Test(arguments: [NSSize(width: 1100, height: 760), NSSize(width: 1600, height: 1050)])
    func switchingConversationsAlwaysShowsTheNewestMessage(size: NSSize) async throws {
        var conversations: [String: JSONValue] = [
            "w-long": Self.conversation("w-long", count: 85, subject: "The decision inbox"),
            "w-short": Self.conversation("w-short", count: 4, subject: "A quick question"),
        ]
        var newest = ["w-long": "w-long-m-85", "w-short": "w-short-m-4"]
        // Eighty messages with every fourth or ninth one, and maybe the last two, a report 30 to 100 lines long.
        for (lines, every, lastTall) in [(30, 4, 0), (30, 4, 2), (30, 9, 2), (60, 4, 0), (60, 9, 0), (60, 9, 2), (100, 4, 0), (100, 9, 2)] {
            let id = "w-\(lines)-\(every)-\(lastTall)"
            conversations[id] = Self.shaped(id, count: 80, lines: lines, every: every, lastTall: lastTall)
            newest[id] = "\(id)-m-80"
        }
        let h = await Self.harness(conversations, size: size)
        defer { h.window.contentView = nil; h.window.close() }
        let delays: [Duration] = [.zero, .milliseconds(20), .milliseconds(150)]
        var steps: [(String, Duration)] = []
        for (n, id) in newest.keys.sorted().filter({ $0 != "w-short" }).enumerated() {
            steps += [("w-short", delays[n % 3]), (id, delays[(n + 1) % 3])]
        }
        // Back and forth between two long ones. No step picks the conversation already open: that opens nothing.
        steps += [("w-30-4-2", .milliseconds(20)), ("w-long", .zero), ("w-30-4-2", .milliseconds(150)), ("w-long", .milliseconds(150))]
        var failures: [String] = []
        for (n, (id, delay)) in steps.enumerated() {
            let scrolls = InboxRowProbe.scrolls
            if let problem = await h.open(id, newest: newest[id]!, delay: delay) {
                let s = Self.conversationScroll(in: h.view)
                failures.append("step \(n) \(id) after \(delay): \(problem); offset \(Int(s?.documentVisibleRect.minY ?? 0)) of \(Int(s?.documentView?.frame.height ?? 0))")
            }
            if InboxRowProbe.scrolls - scrolls != 1 { failures.append("step \(n) \(id): \(InboxRowProbe.scrolls - scrolls) scrolls") }
        }
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
    }

    static func shaped(_ id: String, count: Int, lines: Int, every: Int, lastTall: Int) -> JSONValue {
        var ms: [JSONValue] = []
        for i in 1...count {
            guard case .object(var m) = Self.message(id, i) else { continue }
            if i % every == 0 || i > count - lastTall {
                m["text"] = .string((1...lines).map { "Line \($0) of a long report with `code` and a path App/Sources/UI/X\($0).swift" }.joined(separator: "\n"))
            }
            ms.append(.object(m))
        }
        return .object(["id": .string(id), "kind": "mail", "subject": "Shaped", "seat": "Tooling", "state": "waiting_on_you",
                        "updatedAt": "2026-12-04T10:00:00Z", "messages": .array(ms)])
    }

    /// While he is at the newest message, a message that arrives keeps the newest in view; once he has scrolled
    /// up, the wheel moves the rows by what it asked and a message that arrives leaves his place alone. Scrolling
    /// far up shows the older messages. At a 730, 820 and 1100-point reading column: the older messages' lazy
    /// stack estimated its height again when the conversation redrew, and how far that moved the rows below it
    /// depended on the width.
    @Test(arguments: [730, 820, 1100])
    func aMessageArrivingWhileOpen(column: Int) async throws {
        let store = AppDefaults.store
        let savedWidth = store.object(forKey: "contentWidth")
        store.set(max(column, 820), forKey: "contentWidth")
        defer { if let savedWidth { store.set(savedWidth, forKey: "contentWidth") } else { store.removeObject(forKey: "contentWidth") } }
        let id = "w-30-4-2"
        var current = Self.shaped(id, count: 80, lines: 30, every: 4, lastTall: 2)
        // The column is the window's width less the reader's 20-point margins, up to the width setting.
        let h = await Self.harness([id: current, "w-short": Self.conversation("w-short", count: 4, subject: "Short")],
                                   size: NSSize(width: CGFloat(column + 40), height: 760))
        defer { h.window.contentView = nil; h.window.close() }
        var problems: [String] = []
        if let p = await h.open(id, newest: "\(id)-m-80", delay: .milliseconds(20)) { problems.append("open: \(p)") }

        /// The poll brings message `n`: tall when `lines` is set.
        func arrive(_ n: Int, lines: Int?) async {
            guard case .object(var o) = current, case .array(var ms) = o["messages"]!, case .object(var m) = Self.message(id, n) else { return }
            if let lines { m["text"] = .string((1...lines).map { "New line \($0)" }.joined(separator: "\n")) }
            ms.append(.object(m))
            o["messages"] = .array(ms)
            o["updatedAt"] = .string("2026-12-04T11:\(String(format: "%02d", n % 60)):00Z")
            current = .object(o)
            await h.plugin.setConversation(id, current)
            await h.model.inbox.refresh(target: "winbox", client: h.client)
        }

        // Following: a short message, then a tall one, each ends in view.
        let scrolls = InboxRowProbe.scrolls
        await arrive(81, lines: nil)
        if let p = await h.settled(newest: "\(id)-m-81") { problems.append("short arrival: \(p)") }
        await arrive(82, lines: 40)
        if let p = await h.settled(newest: "\(id)-m-82") { problems.append("tall arrival: \(p)") }
        #expect(InboxRowProbe.scrolls == scrolls, "an arriving message issues no scroll")

        // Scrolled up: the message at the top of the view stays where it is.
        let scroll = try #require(Self.conversationScroll(in: h.view))
        func wheel(_ delta: Int32) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0),
                  let event = NSEvent(cgEvent: cg) else { return }
            scroll.scrollWheel(with: event)
        }
        let newestTop = InboxRowProbe.frames["\(id)-m-82"]?.minY
        for _ in 0..<5 { wheel(300); await h.pump(for: .milliseconds(40)) }
        await h.pump(for: .milliseconds(200))
        let wheeled = InboxRowProbe.frames["\(id)-m-82"].flatMap { now in newestTop.map { now.minY - $0 } }
        if wheeled.map({ abs($0 - 1500) > 2 }) ?? true {
            problems.append("five 300-point wheel steps moved the newest message by \(String(describing: wheeled))")
        }
        let viewport = scroll.contentView.bounds.height
        func topRow() -> (String, CGFloat)? {
            InboxRowProbe.frames.filter { $0.value.maxY > 0 && $0.value.minY < viewport }.min { $0.value.minY < $1.value.minY }.map { ($0.key, $0.value.minY) }
        }
        let before = try #require(topRow())
        await arrive(83, lines: 40)
        await h.pump(for: .milliseconds(400))
        let after = topRow()
        if after?.0 != before.0 || abs((after?.1 ?? 9999) - before.1) > 2 {
            problems.append("scrolled up: \(before) became \(String(describing: after))")
        }

        // Far up, in the older messages: rows show.
        for _ in 0..<30 { wheel(1000); await h.pump(for: .milliseconds(20)) }
        await h.pump(for: .milliseconds(300))
        let older = InboxRowProbe.frames.filter { $0.value.maxY > 0 && $0.value.minY < viewport }.keys.sorted()
        if older.isEmpty { problems.append("far up: nothing shows at offset \(scroll.documentVisibleRect.minY)") }
        #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
    }
}
#endif
