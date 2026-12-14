import AppKit
import Darwin
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

@Suite(.serialized) @MainActor struct RootResizeTests {
    enum Page: String, CaseIterable {
        case session, workspaceSession, inboxIndex, inboxReader, inboxLongReader
    }

    /// A message of a 200-message conversation: the switching tests' mix of reports with lists and a code block,
    /// short notes and paragraphs, with a longer code block in every seventh and a table in every twenty-fifth.
    static func longMessage(_ i: Int) -> JSONValue {
        guard case .object(var message) = InboxSwitchingTests.message("long", i) else { return .null }
        var text = message["text"]?.stringValue ?? ""
        if i % 7 == 0 {
            let body = (1...30).map { "    let step\($0) = reader.measure(row: \($0), width: column.width) // keeps the cached size" }
            text += "\n\n```swift\nfunc layOut(_ reader: Reader) {\n" + body.joined(separator: "\n") + "\n}\n```"
        }
        if i % 25 == 0 { text += "\n\n" + studyTable(columns: 4, rows: 8) }
        message["text"] = .string(text)
        return .object(message)
    }

    @Test(arguments: Page.allCases) func resizeRoot(page: Page) async throws {
        let model = try SidebarTestFixture.model(projects: 22)
        let host = try #require(model.hosts.first)
        let session = try #require(host.agent("p0-w0-s0"))
        let ref = AgentRef(serverId: host.id, agentId: session.id)
        let table = studyTable(columns: 6, rows: 24)
        let prose = String(repeating: "The reader checks each module and records its result in the report. ", count: 32)
        let reply = "## Inspection\n\n" + prose + "\n\n" + table + "\n\n" + prose
        let readerID = "resize-reader"

        switch page {
        case .session, .workspaceSession:
            if page == .workspaceSession {
                let id = try #require(session.workspaceId)
                host.workspaces[id] = try #require(Workspace(
                    ["id": .string(id), "projectId": "resize-project", "projectDisplayName": "Resize fixture",
                     "projectKind": "git", "projectRootPath": .string(session.cwd),
                     "workspaceDirectory": .string(session.cwd)]))
            }
            seedTimeline(for: session.id, in: host, reply: reply, prose: prose)
            model.open(ref)
            try #require((model.currentWorkspace != nil) == (page == .workspaceSession))
        case .inboxIndex, .inboxReader, .inboxLongReader:
            var reader = InboxNavigationTests.conversation(readerID, "waiting_on_you", "12:00")
            reader.messages = (0..<19).map { i in
                ["id": .string("resize-message-\(i)"), "from": "Engine", "text": .string(reply)]
            }
            if page == .inboxLongReader { reader.messages = (1...200).map(Self.longMessage) }
            let plugin = IndexInboxPlugin([reader] + (0..<18).map {
                InboxNavigationTests.conversation("resize-\($0)", "waiting_on_you", "11:00", snippet: prose)
            })
            model.inboxClientForTests = InboxClient(transport: plugin)
            // Keep the fixture's snapshot while the root's regular inbox poll task is mounted.
            await model.inbox.refresh(target: host.id, client: model.inboxClient(), now: Date().addingTimeInterval(3600))
            model.inboxGroups = model.makeInboxGroups()
            model.destination = .inbox
            if page == .inboxReader { await model.inbox.select(readerID, client: model.inboxClient()) }
        }

        TimelineFollowCounters.geometry = TimelineFollowGeometry(offset: 0, height: 0, viewport: 0)
        let mount = ResizeWindow(model: model, page: page)
        defer { mount.close() }
        try #require(await mount.until { mount.sidebarShown && mount.window.toolbar != nil })
        var mounted: (display: DisplayItemCache, range: Range<Int>)?
        switch page {
        case .session, .workspaceSession:
            try #require(await mount.until { !tableViews(in: mount.host).isEmpty })
            if page == .session {
                let target = try #require(model.keyboard.timeline(ref))
                try await mount.resizeAroundReturnChip(target) {
                    let result = host.timelines[session.id]?.applyStream(
                        ["epoch": "resize", "seq": 79, "event": ["type": "timeline", "item": [
                            "type": "assistant_message", "messageId": "resize-reply-79", "text": "The full report is ready."
                        ]]])
                    #expect(result == .applied)
                }
            }
            let display = model.sessionDisplayCaches.cache(for: ref)
            let count = page == .session ? 80 : 79
            try #require(display.list().count == count)
            let reading = model.readingState(for: ref)
            let first = page == .session ? 0 : 13
            reading.window = TimelineWindow(firstID: display.list().id(first), count: nil)
            try #require(await mount.until { display.mountedRange == first..<count })
            if page == .workspaceSession {
                // Leave the bottom after the window is set: a key scroll schedules the window's edge check,
                // which would extend a window set after it.
                try await moveAwayFromBottom(mount, model: model, ref: ref)
                try #require(display.mountedRange == first..<count)
            }
            mounted = (display, first..<count)
            mount.recorder.noteTimeline(session: session.id, displayItems: display.list().count,
                                        mountedRange: display.mountedRange, followingBottom: false)
        case .inboxIndex:
            try #require(await mount.until { InboxKeyboardTests.find(NSTextField.self, in: mount.host) != nil })
            try #require(model.inboxGroups.index.rows.count == 19)
        case .inboxReader:
            try #require(await mount.until { InboxRowProbe.frames["resize-message-18"] != nil })
            try #require(model.inbox.open?.messages.count == 19)
        case .inboxLongReader:
            // Opening the conversation from the index, in the live window: the longest the main thread is held
            // and the time until the newest message is placed.
            try #require(await mount.until { model.inboxGroups.index.rows.count == 19 })
            try await mount.open(readerID, newest: "long-m-200", model: model)
            try #require(model.inbox.open?.messages.count == 200)
        }
        try await mount.sweep()
        // The sweep resized the window that was set; nothing replaced it while it ran.
        if let mounted { #expect(mounted.display.mountedRange == mounted.range) }
    }

    private enum Arrival: String {
        case edits, fields, markdown, messages

        func entries(count: Int) -> [JSONValue] {
            (1...count).map { index in
                let item: JSONValue
                switch self {
                case .messages:
                    item = ["type": "user_message", "messageId": .string("message-\(index)"),
                            "text": .string("Inspect module \(index).")]
                case .edits, .fields, .markdown:
                    let detail: JSONValue
                    if self == .markdown {
                        // A list of 380 items and ten fenced code blocks: each item was its own view, and
                        // each code block still is.
                        var text = (0..<380).map { "- item \(index)_\($0) of the tool's report" }
                        for block in 0..<10 { text.append("```\nlet block\(index)_\(block) = 1\nprint(block)\n```") }
                        detail = ["type": "plain_text", "label": "Report", "text": .string(text.joined(separator: "\n"))]
                    } else if self == .edits {
                        let lines = (0..<400).map { "+let field\(index)_\($0) = \($0)" }
                        detail = ["type": "edit", "filePath": "Module.swift", "unifiedDiff": .string(lines.joined(separator: "\n"))]
                    } else {
                        var fields: [String: JSONValue] = [:]
                        for key in 0..<400 { fields["field\(index)_\(key)"] = .string("value") }
                        detail = ["type": "custom", "input": .object(fields)]
                    }
                    item = ["type": "tool_call", "callId": .string("call-\(index)"), "name": .string(rawValue),
                            "status": "completed", "detail": detail]
                }
                let seq = JSONValue.number(Double(index))
                return ["seqStart": seq, "seqEnd": seq, "item": item]
            }
        }
    }

    @Test(arguments: [1, 5, 20, 50]) func expandedToolPage(count: Int) async throws {
        try await withFullTimelineDetail {
            for arrival in [Arrival.fields, .edits, .markdown] {
                try await measurePage(arrival, count: count)
            }
        }
    }

    @Test func separateMessagesInOnePage() async throws {
        try await withFullTimelineDetail { try await measurePage(.messages, count: 200) }
    }

    private func measurePage(_ arrival: Arrival, count: Int) async throws {
        // Open the session at the bottom before delivering one catch-up page.
        let model = try SidebarTestFixture.model(projects: 22)
        let host = try #require(model.hosts.first)
        let id = "p0-w0-s0"
        let ref = AgentRef(serverId: host.id, agentId: id)
        for agent in host.agents.values {
            host.childSummaries["child-" + agent.id] = SessionActivityTests.child("child-" + agent.id, of: agent.id, .running, .running)
        }
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "measure", "endCursor": ["seq": 0],
                            "entries": [["seqStart": 0, "seqEnd": 0, "item": ["type": "user_message", "text": "Review the changes."]]]])
        host.timelines[id] = timeline
        model.open(ref)
        let window = ResizeWindow(model: model, page: .session)
        defer { window.close() }
        try #require(await window.until {
            window.sidebarShown && model.keyboard.timeline(ref) != nil && TimelineFollowCounters.geometry.viewport > 0
                && StallRecorder.shared.timelineIsFollowingBottom() == true
        })
        for _ in 0..<20 { await window.pass() }
        try #require(TimelineFollowCounters.geometry.nearBottom && StallRecorder.shared.timelineIsFollowingBottom() == true)
        let page: JSONValue = ["direction": "after", "epoch": "measure", "entries": .array(arrival.entries(count: count)),
                               "endCursor": ["seq": .number(Double(count))]]

        // Sample each main-actor turn through the deferred follow corrections.
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        window.watchdog.enter("page arrival")
        defer { window.watchdog.expectNoStall() }
        let before = try #require(SessionOpenPhases.footprintMB())
        var peak = before
        var rowsPerStep: [Int] = []
        let textViewsBefore = Self.count(ReplyTextHostView.self, in: window.host)
        window.resetPeak()
        for step in 0..<60 {
            let rows = metrics.rows
            await window.pass("page \(step)") {
                if step == 0 { host.timelines[id]?.applyPage(page) }
            }
            rowsPerStep.append(metrics.rows - rows)
            peak = max(peak, try #require(SessionOpenPhases.footprintMB()))
        }
        let display = model.sessionDisplayCaches.cache(for: ref)
        // Markdown previews are prepared off the main actor and draw when their preparation lands; the
        // hold counts until every one is prepared and every preview that waited has drawn or gone.
        if arrival == .markdown {
            func held() -> Int {
                (host.timelines[id]?.rows ?? []).filter { row in
                    guard case .toolCall(_, _, _, let detail, _, _) = row.item, let text = ToolPreview.markdown(detail) else { return false }
                    return display.renders.holdsMarkdown(.init(rowID: row.id, slot: TimelineRenderCache.toolMarkdownSlot), text: text)
                }.count
            }
            let settled = await window.until {
                held() == count
                    && metrics.count(of: "toolMarkdownReady") + metrics.count(of: "toolMarkdownCancelled")
                        == metrics.count(of: "toolMarkdownWait")
            }
            #expect(settled, "markdown \(count): \(held()) previews prepared, \(metrics.summary)")
            peak = max(peak, try #require(SessionOpenPhases.footprintMB()))
        }
        if arrival != .messages {
            let textViews = Self.count(ReplyTextHostView.self, in: window.host) - textViewsBefore
            print("MOUNTED \(arrival) \(count): \(textViews) text views, geometry \(TimelineFollowCounters.geometry), "
                  + "follow \(TimelineFollowCounters.log.suffix(6))")
        }
        #expect(host.timelines[id]?.rows.count == count + 1)
        #expect(display.list().count == (arrival == .messages ? count + 1 : 2))
        #expect(metrics.rows > 0)
        if arrival == .messages { #expect(metrics.rows < count) }
        #expect(StallRecorder.shared.timelineIsFollowingBottom() == true)
        let arrivalHold = window.longestHold
        print("PAGE \(arrival) \(count) hold=\(arrivalHold) at \(window.longestStep) stepCPUms=\(window.longestHoldCPU) "
              + "window=\(window.host.bounds.size) scale=\(window.window.backingScaleFactor) "
              + "footprint=\(before)..\(peak) toolWidth=\(display.renders.toolWidth.map { "\($0)" } ?? "none") "
            + "rows=\(rowsPerStep) \(metrics.summary)")

        // Release the session's representables while the enclosing window still exists, and measure it.
        window.resetPeak()
        let mounted = try #require(SessionOpenPhases.footprintMB())
        var unmountPeak = mounted
        for step in 0..<5 {
            await window.pass("unmount") {
                if step == 0 { window.host.rootView = AnyView(EmptyView()) }
            }
            unmountPeak = max(unmountPeak, try #require(SessionOpenPhases.footprintMB()))
        }
        let unmountHold = window.longestHold
        print("UNMOUNT \(arrival) \(count) hold=\(unmountHold) peakCPU=\(window.peakCPU) "
              + "footprint=\(mounted)..\(unmountPeak)")

        // One expanded group of tool calls arrives and leaves without holding the main thread or growing
        // the process: each preview is one text view however many lines or fields it draws, and a
        // Markdown preview adds one only for each code block.
        if arrival != .messages {
            if arrival == .fields {
                // These short values fit with or without the vertical scrollbar.
                #expect(metrics.count(of: "toolText") == count)
                #expect(metrics.count(of: "toolTextMeasure") == count)
            } else {
                #expect(arrivalHold < .milliseconds(500), "\(arrival) \(count) arrival held \(arrivalHold)")
            }
            if arrival == .markdown {
                // Each preview's Markdown was parsed and its document built off the main actor.
                #expect(metrics.count(of: "markdown") == 0, "markdown \(count): \(metrics.summary)")
                #expect(metrics.count(of: "document") == 0, "markdown \(count): \(metrics.summary)")
            }
            #expect(peak - before < 150, "\(arrival) \(count) arrival grew \(before)..\(peak) MB")
            #expect(window.peakCPU < .milliseconds(500), "\(arrival) \(count) unmount used \(window.peakCPU) CPU")
            #expect(unmountPeak - mounted < 150, "\(arrival) \(count) unmount grew \(mounted)..\(unmountPeak) MB")
        }
    }

    private static func count<V: NSView>(_ type: V.Type, in view: NSView) -> Int {
        (view is V ? 1 : 0) + view.subviews.reduce(0) { $0 + count(type, in: $1) }
    }

    private func seedTimeline(for id: String, in host: HostStore, reply: String, prose: String) {
        var timeline = AgentTimeline()
        let entries: [JSONValue] = (0..<79).map { i in
            let seq = JSONValue.number(Double(i))
            let text: String
            let type: String
            if i.isMultiple(of: 2) {
                type = "assistant_message"
                text = switch i % 8 {
                case 6: "Result \(i)\n\n" + reply
                case 4: prose
                default: "The selected tests passed."
                }
            } else {
                type = "user_message"
                text = "Review the next module."
            }
            let item: JSONValue = ["type": .string(type), "messageId": .string("resize-\(i)"), "text": .string(text)]
            return ["seqStart": seq, "seqEnd": seq, "item": item]
        }
        timeline.applyPage(["direction": "tail", "epoch": "resize", "entries": .array(entries),
                            "startCursor": ["seq": 0], "endCursor": ["seq": 78]])
        host.timelines[id] = timeline
    }

    private func moveAwayFromBottom(_ mount: ResizeWindow, model: AppModel, ref: AgentRef) async throws {
        try #require(await mount.until {
            let geometry = TimelineFollowCounters.geometry
            return geometry.viewport > 0 && geometry.height > geometry.viewport + 1000
        })
        let keys = try #require(model.keyboard.timeline(ref)?.scrolls)
        let previousScrolls = TimelineFollowCounters.scrolls
        // Use the app's keyboard scroll path so the offscreen window does not need wheel focus. One page up
        // from the newest item: the edge check the key schedules 64 ms later finds the top row far from the
        // window's first item and the window already at the newest, so it leaves the window as it is. A move
        // to the top would put the window's first item on screen, and the check would extend the window.
        keys.request(.pages(-1))
        try #require(await mount.until {
            TimelineFollowCounters.scrolls > previousScrolls
                && !TimelineFollowCounters.geometry.nearBottom
        }, "Geometry: \(TimelineFollowCounters.geometry), key scrolls: \(TimelineFollowCounters.scrolls - previousScrolls)")
    }
}

@MainActor private final class ResizeWindow {
    private let chrome: ChromeWindow
    var window: NSWindow { chrome.window }
    var host: NSHostingView<AnyView> { chrome.hosting }
    let recorder: StallRecorder
    private let page: RootResizeTests.Page
    let watchdog = MainThreadWatchdog(limit: .seconds(1))
    /// The longest a step may hold the main thread. The inbox reader measures each message's text once per width,
    /// across the cores, and draws only the lines on screen, so its steps hold it about as long as the session's.
    /// A 200-message conversation lays out every message in a bubble at each new width, about 650 ms on the
    /// test Mac when opened or resized.
    private let limit: Duration
    private let clock = SuspendingClock()
    private(set) var longestHold: Duration = .zero
    private(set) var longestHoldCPU: Double = 0
    /// The busiest step can differ from the one whose sleep resumed latest.
    private(set) var peakCPU: Duration = .zero
    /// The inbox reader's own text work (building, measuring, laying out) during the longest step.
    private var longestHoldText: Duration = .zero
    private var longestHoldTextParts = ""
    private(set) var longestStep = ""
    private var mostComposerProposals = 0
    private var mostComposerLayouts = 0
    private var mostComposerStep = ""

    init(model: AppModel, page: RootResizeTests.Page) {
        self.page = page
        limit = page == .inboxReader ? .milliseconds(300) : page == .inboxLongReader ? .milliseconds(800) : .seconds(1)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        recorder = StallRecorder(directory: directory, tick: .milliseconds(25), heartbeatInterval: .milliseconds(25),
                                 reportTimes: [.seconds(1), .seconds(5), .seconds(10), .seconds(20), .seconds(30)])
        recorder.noteDestination(model.destination)
        recorder.start()
        chrome = ChromeWindow(model, dark: false, stallRecorder: recorder)
    }

    func resetPeak() {
        longestHold = .zero
        peakCPU = .zero
    }

    var sidebarShown: Bool {
        func hasSidebar(_ view: NSView) -> Bool {
            if let anchor = view as? NavPaneAnchor.AnchorView, anchor.pane == .sidebar { return true }
            return view.subviews.contains { hasSidebar($0) }
        }
        return hasSidebar(host)
    }

    func close() {
        defer { watchdog.stop() }
        chrome.close()
        recorder.stop()
        if let text = try? String(contentsOf: recorder.file, encoding: .utf8) {
            print("RESIZE recorder \(text)")
        }
        try? FileManager.default.removeItem(at: recorder.directory)
    }

    /// Measure synchronous resize/layout and the deferred work before the next main-actor turn.
    func pass(_ step: String = "settle", pause: Duration = .milliseconds(10), action: () -> Void = {}) async {
        let composerBefore = ComposerTextMeasurement.calls
        let layoutsBefore = ComposerTextMeasurement.layouts
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let textBefore = InboxTextSizes.mainTime
        let buildBefore = InboxTextSizes.buildTime
        let widthsBefore = InboxTextSizes.widths
        let laidOutBefore = InboxTextSizes.laidOut
        // Start the watchdog's interval at this main-thread turn, alongside the direct measurement.
        watchdog.enter("\(page.rawValue) \(step)")
        let start = clock.now
        action()
        chrome.frameView.layoutSubtreeIfNeeded()
        let end = clock.now
        try? await Task.sleep(for: pause, tolerance: .zero, clock: clock)
        let hold = max(start.duration(to: end), end.duration(to: clock.now) - pause)
        let cpuNanos = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu
        peakCPU = max(peakCPU, .nanoseconds(cpuNanos))
        let composerCalls = ComposerTextMeasurement.calls - composerBefore
        if composerCalls > mostComposerProposals {
            mostComposerProposals = composerCalls
            mostComposerStep = step
        }
        mostComposerLayouts = max(mostComposerLayouts, ComposerTextMeasurement.layouts - layoutsBefore)
        if hold > longestHold {
            longestHold = hold
            longestHoldCPU = Double(cpuNanos) / 1_000_000
            longestHoldText = InboxTextSizes.mainTime - textBefore
            longestHoldTextParts = "\(InboxTextSizes.buildTime - buildBefore) building, "
                + "\(InboxTextSizes.widths - widthsBefore) new widths, \(InboxTextSizes.laidOut - laidOutBefore) layouts"
            longestStep = step
        }
    }

    func until(_ ready: () -> Bool) async -> Bool {
        let deadline = clock.now.advanced(by: .seconds(8))
        while clock.now < deadline {
            await pass()
            if ready() { return true }
        }
        return false
    }

    /// Opens a conversation from the index as a click on its row does, and reports the longest hold of the main
    /// thread from the click until the newest message is placed, and how long that took.
    func open(_ id: String, newest: String, model: AppModel) async throws {
        let setupStalls = watchdog.takeStalls()
        if !setupStalls.isEmpty { print("RESIZE \(page.rawValue) setup \(setupStalls)") }
        InboxRowProbe.frames = [:]
        longestHold = .zero
        InboxTextSizes.built = 0
        watchdog.enter("\(page) open")
        let start = clock.now
        let client = model.inboxClient()
        let selecting = Task { await model.inbox.select(id, client: client) }
        try #require(await until { InboxRowProbe.frames[newest] != nil })
        let placed = start.duration(to: clock.now)
        await selecting.value
        print("RESIZE \(page.rawValue) open: newest placed after \(placed), peak \(longestHold) at \(longestStep), "
              + "step CPU \(longestHoldCPU) ms, reader text \(longestHoldText) in that step (\(longestHoldTextParts)), "
              + "\(InboxTextSizes.built) documents built")
        #expect(longestHold <= limit, "\(page.rawValue) open at \(longestStep): \(longestHold)")
        watchdog.expectNoStall()
    }

    private func resize(_ width: CGFloat, _ height: CGFloat) async throws {
        recorder.action(.resize)
        await pass("\(Int(width))×\(Int(height))") { window.setContentSize(NSSize(width: width, height: height)) }
        try #require(abs(host.bounds.width - width) < 1 && abs(host.bounds.height - height) < 1,
                     "Hosting view is \(host.bounds.size) after requesting \(width)×\(height)")
        try #require(longestHold <= limit, "\(page.rawValue) at \(longestStep): \(longestHold)")
    }

    /// Compare both chip states at the same window size. Count writes as well as comparing the
    /// final geometry so a viewport change that reverses before the next test turn still fails.
    func resizeAroundReturnChip(_ target: TimelineKeyTarget, append: () -> Void) async throws {
        let setupStalls = watchdog.takeStalls()
        if !setupStalls.isEmpty { print("RESIZE \(page.rawValue) setup \(setupStalls)") }
        longestHold = .zero
        watchdog.enter("following and reading at the same window size")
        defer { watchdog.expectNoStall() }

        try #require(await until { TimelineFollowCounters.geometry.nearBottom && TimelineFollowCounters.geometry.viewport > 0 })
        let width: CGFloat = 1153
        let height = host.bounds.height
        try await resize(width, height)
        try #require(await until {
            StallRecorder.shared.timelineIsFollowingBottom() == true && TimelineFollowCounters.geometry.nearBottom
        })
        let timeline = try #require(InboxConversationTests.scrollViews(in: host).max { $0.bounds.width < $1.bounds.width })
        let viewport = TimelineFollowCounters.geometry.viewport
        let bottomInset = timeline.contentInsets.bottom
        try #require(viewport > 0 && bottomInset > 0)
        print("RESIZE following viewport \(viewport), bottom inset \(bottomInset)")

        for cycle in 0..<3 {
            var writes = StallRecorder.shared.viewportHeightSample().writes
            await pass("show return chip") { target.scrolls.request(.points(-48)) }
            try await expectViewport(viewport, after: "show return chip", following: false, since: writes)
            #expect(timeline.contentInsets.bottom == bottomInset)

            writes = StallRecorder.shared.viewportHeightSample().writes
            try await resize(width + 1, height)
            let observation: Duration = cycle == 2 ? .seconds(16) : .milliseconds(300)
            try await expectViewport(viewport, after: "resize with the return chip", following: false,
                                     since: writes, observation: observation)
            if cycle == 1 {
                writes = StallRecorder.shared.viewportHeightSample().writes
                await pass("reply arrival", action: append)
                try await expectViewport(viewport, after: "reply arrival while reading", following: false, since: writes)
            }

            // Keep the chip shown for the subsequent resize sweep.
            if cycle == 2 { break }
            try await resize(width, height)
            writes = StallRecorder.shared.viewportHeightSample().writes
            if cycle == 0 { expectReturnChipHitTarget(in: timeline) }
            await pass("hide return chip") { target.bottom.request() }
            try await expectViewport(viewport, after: "hide return chip", following: true, since: writes)
            #expect(timeline.contentInsets.bottom == bottomInset)
        }
    }

    private func expectReturnChipHitTarget(in timeline: NSScrollView) {
        let frame = timeline.convert(timeline.bounds, to: nil)
        let columnWidth = min(Theme.chatMaxWidth, frame.width - 32)
        // The chip sits at the right edge of the column, four points above the inset.
        let point = CGPoint(x: frame.midX + columnWidth / 2 - 16,
                            y: frame.minY + timeline.contentInsets.bottom + 4 + 14)
        let hit = chrome.frameView.hitTest(chrome.frameView.superview?.convert(point, from: nil) ?? point)
        #expect(hit === host, "The hosting view receives the chip's hit above the timeline")
    }

    private func expectViewport(_ expected: CGFloat, after step: String, following: Bool, since writes: Int,
                                observation: Duration = .milliseconds(300)) async throws {
        try #require(await until {
            StallRecorder.shared.timelineIsFollowingBottom() == following
        }, "Expected follow to be \(following) after \(step)")
        let deadline = clock.now.advanced(by: observation)
        while clock.now < deadline {
            await pass(step, pause: .milliseconds(50))
            try #require(longestHold <= limit, "\(page.rawValue) at \(longestStep): \(longestHold)")
        }
        let sample = StallRecorder.shared.viewportHeightSample()
        let count = sample.writes - writes
        let viewport = TimelineFollowCounters.geometry.viewport
        print("RESIZE viewport \(viewport) after \(step), \(count) writes, recent heights \(sample.heights)")
        #expect(StallRecorder.shared.timelineIsFollowingBottom() == following)
        #expect(count == 0, "Viewport changed after \(step): \(sample.heights)")
        #expect(viewport == expected)
    }

    func sweep() async throws {
        let setupStalls = watchdog.takeStalls()
        if !setupStalls.isEmpty { print("RESIZE \(page.rawValue) setup \(setupStalls)") }
        longestHold = .zero
        mostComposerProposals = 0
        mostComposerLayouts = 0
        defer {
            print("RESIZE \(page.rawValue) peak \(longestHold) at \(longestStep), step CPU \(longestHoldCPU) ms, "
                  + "reader text \(longestHoldText) in that step (\(longestHoldTextParts))")
            watchdog.expectNoStall()
        }
        watchdog.enter("\(page) width and height sweep")
        if page == .session || page == .workspaceSession {
            // Match the recorded viewport after the title bar and the composer take their space.
            let height = host.bounds.height + (709 - TimelineFollowCounters.geometry.viewport)
            try await resize(host.bounds.width, height)
            try #require(await until { abs(TimelineFollowCounters.geometry.viewport - 709) < 1 })
            try await resize(host.bounds.width, height - 24)
            try #require(await until { abs(TimelineFollowCounters.geometry.viewport - 685) < 1 })
        }
        // Cross the reading column's width cap with the sidebar open.
        let widths: [CGFloat] = [1320, 1160, 1152, 1144, 1100, 904, 1500, 1700, 904, 1320]
        for width in widths {
            try await resize(width, 880)
            try await resize(width, 856)
        }
        watchdog.enter("\(page) small-step resize")
        // Feed the resize steps used during a drag to the offscreen host, without a window-server gesture.
        do {
            host.viewWillStartLiveResize()
            defer { host.viewDidEndLiveResize() }
            for step in 0..<96 {
                let delta = step < 48 ? step : 96 - step
                try await resize(1320 - CGFloat(delta * 6), 880 - CGFloat(delta) / 2)
            }
        }
        watchdog.enter("\(page) sidebar toggle")
        for shown in [false, true] {
            await pass("sidebar \(shown ? "expand" : "collapse")") {
                NotificationCenter.default.post(name: .toggleSidebar, object: nil)
            }
            try #require(await until { sidebarShown == shown })
            try await resize(904, 856)
            try await resize(1320, 880)
        }
        watchdog.enter("\(page) after resize")
        try await resize(1320, 856)
        let deadline = clock.now.advanced(by: .seconds(1))
        while clock.now < deadline {
            await pass("after resize", pause: .milliseconds(100))
            try #require(longestHold <= limit, "\(page.rawValue) at \(longestStep): \(longestHold)")
        }
        if page == .session || page == .workspaceSession {
            // One resize formerly sent thousands of finite-width proposals to the native composer.
            print("RESIZE \(page.rawValue) peak composer proposals \(mostComposerProposals) at \(mostComposerStep), "
                  + "peak text layouts \(mostComposerLayouts)")
            #expect(mostComposerProposals <= 512, "\(page.rawValue) at \(mostComposerStep)")
        }
    }
}
