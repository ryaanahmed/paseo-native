import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The session page in the real root window while the person writes a long message, sends it and
/// scrolls the followed timeline with the wheel. Each step records main-thread CPU time
/// and how many sizes SwiftUI asked of the native composer.
@Suite(.serialized) @MainActor struct ComposerHangTests {
    /// CPU allowed across one step, including deferred work. The watchdog limits elapsed stalls.
    static let stepCPU = Duration.milliseconds(200)
    /// The most sizes one layout pass may ask of the composer's text view, whatever surrounds it.
    static let mostTextProposals = 16
    /// The most times one pass may lay the composer out: a typing pass asks at six widths, and the composer
    /// changes once inside the pass, so each width is laid out at most twice.
    static let mostComposerLayouts = 12

    struct Case: CustomStringConvertible, Sendable {
        var items: Int
        var width: CGFloat
        var workspace = false
        var explorer = false
        /// Scroll bars that take room from the content, as with a mouse attached or 「始终」 in System Settings.
        var legacy = false
        /// A context ring, a queued message and a long pasted paragraph.
        var extras = false
        var description: String {
            "\(items) items at \(Int(width))\(workspace ? " workspace" : "")\(explorer ? " explorer" : "")"
                + "\(legacy ? " legacy" : "")\(extras ? " extras" : "")"
        }
    }

    @Test(arguments: [Case(items: 3, width: 1320, workspace: true, legacy: true),
                      Case(items: 46, width: 1320, workspace: true, explorer: true, legacy: true),
                      Case(items: 3, width: 1320, workspace: true, extras: true),
                      Case(items: 3, width: 760, workspace: true, legacy: true, extras: true)])
    func writeSendAndWheel(_ setup: Case) async throws {
        let model = try SidebarTestFixture.model(projects: 4)
        let host = try #require(model.hosts.first)
        let id = "p0-w0-s0"
        let ref = AgentRef(serverId: host.id, agentId: id)
        var agent: [String: JSONValue] = ["id": .string(id), "workspaceId": "p0-w0", "cwd": "/test/project-0",
                                          "title": "Composer fixture", "status": "running"]
        if setup.extras {
            agent["lastUsage"] = ["contextWindowMaxTokens": 200_000, "contextWindowUsedTokens": 143_000, "totalCostUsd": 3.25]
            model.queue[id] = [QueuedMessage(text: "Then run the whole suite and report the counts.", images: [])]
        }
        defer { model.queue[id] = nil }
        host.agents[id] = try #require(Agent(.object(agent)))
        if setup.legacy {
            UserDefaults.standard.setVolatileDomain(["AppleShowScrollBars": "Always"], forName: UserDefaults.argumentDomain)
        }
        defer { UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain) }
        if setup.workspace {
            host.workspaces["p0-w0"] = try #require(Workspace(
                ["id": "p0-w0", "projectId": "hang-project", "projectDisplayName": "Hang fixture",
                 "projectKind": "git", "projectRootPath": "/test/project-0", "workspaceDirectory": "/test/project-0"]))
        }
        AppDefaults.store.set(setup.explorer, forKey: "explorer.visible")
        defer { AppDefaults.store.removeObject(forKey: "explorer.visible") }
        host.timelines[id] = Self.timeline(items: setup.items)
        model.saveDraft("", for: id)
        model.open(ref)
        let window = HangWindow(model: model)
        defer { window.close() }
        window.chrome.window.setContentSize(NSSize(width: setup.width, height: 880))
        try #require(await window.until {
            TimelineFollowCounters.geometry.viewport > 0 && StallRecorder.shared.timelineIsFollowingBottom() == true
        })
        for _ in 0..<20 { _ = await window.pass("settle") }
        let editor = try #require(window.composer())
        let timeline = try #require(window.timelineScroll())
        if setup.legacy { window.legacyScrollers() }
        print("HANG \(setup) scrollers \(InboxConversationTests.scrollViews(in: window.chrome.hosting).map { "\(Int($0.bounds.width))x\(Int($0.bounds.height)) \($0.scrollerStyle == .legacy ? "legacy" : "overlay")" })")
        print("HANG \(setup) window=\(window.chrome.hosting.bounds.size) scale=\(window.chrome.window.backingScaleFactor)")
        print("HANG \(setup) start viewport=\(TimelineFollowCounters.geometry) display=\(model.sessionDisplayCaches.cache(for: ref).list().count)")
        #expect(TimelineFollowCounters.geometry.height >= TimelineFollowCounters.geometry.viewport - 1)
        window.steps = []

        // Write a message line by line past the composer's twelve-line cap.
        for line in 0..<14 {
            let end = NSRange(location: (editor.string as NSString).length, length: 0)
            editor.insertText("Line \(line) of the message I am writing to the session\n", replacementRange: end)
            for pass in 0..<3 { _ = await window.pass("type \(line).\(pass)") }
        }
        if setup.extras {
            let paragraph = String(repeating: "A pasted paragraph from the build log that wraps across the composer, ", count: 30)
            editor.insertText(paragraph, replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
            for pass in 0..<5 { _ = await window.pass("paste \(pass)") }
        }
        print("HANG \(setup) typed viewport=\(TimelineFollowCounters.geometry.viewport)")

        // Send: the draft empties and the echoed message arrives.
        let draft = editor.string
        editor.insertText("", replacementRange: NSRange(location: 0, length: (draft as NSString).length))
        _ = host.timelines[id]?.applyStream(["epoch": "hang", "seq": .number(Double(setup.items + 10)),
                                             "event": ["type": "timeline", "item": [
                                                "type": "user_message", "messageId": "sent", "text": .string(draft)]]])
        for pass in 0..<10 { _ = await window.pass("send \(pass)") }
        print("HANG \(setup) sent viewport=\(TimelineFollowCounters.geometry.viewport)")

        // A trackpad gesture up and back down, with momentum, then plain wheel steps.
        let gesture: [(Int32, Int64, Int64)] = [(0, 128, 0), (6, 1, 0)] + Array(repeating: (12, 2, 0), count: 8)
            + [(0, 4, 0), (10, 0, 1)] + Array(repeating: (6, 0, 2), count: 6) + [(0, 0, 3)]
        for (index, event) in gesture.enumerated() {
            _ = await window.pass("gesture up \(index)") { window.wheel(timeline, event.0, phase: event.1, momentum: event.2) }
        }
        for pass in 0..<10 { _ = await window.pass("after up \(pass)") }
        for (index, event) in gesture.enumerated() {
            _ = await window.pass("gesture down \(index)") { window.wheel(timeline, -event.0, phase: event.1, momentum: event.2) }
        }
        for pass in 0..<10 { _ = await window.pass("after down \(pass)") }
        for step in 0..<6 {
            _ = await window.pass("wheel \(step)") { window.wheel(timeline, step < 3 ? 40 : -40) }
            _ = await window.pass("wheel \(step) settle")
        }
        for pass in 0..<10 { _ = await window.pass("end \(pass)") }

        // Window resizes with an empty composer and with a long draft.
        for draftLines in [0, 14] {
            let text = (0..<draftLines).map { "Line \($0) of the message I am writing to the session" }.joined(separator: "\n")
            editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            for pass in 0..<5 { _ = await window.pass("draft \(draftLines) \(pass)") }
            for width: CGFloat in [1160, 1100, 904, 1320] {
                _ = await window.pass("resize \(draftLines) \(Int(width))") {
                    window.chrome.window.setContentSize(NSSize(width: width, height: 880))
                }
                for pass in 0..<3 { _ = await window.pass("after resize \(draftLines) \(Int(width)).\(pass)") }
            }
        }

        window.report("\(setup)")
        for step in window.steps {
            #expect(step.cpu < Self.stepCPU, "\(setup) \(step.name) used \(step.cpu) of main-thread CPU")
            #expect(step.proposals <= Self.mostTextProposals, "\(setup) \(step.name) asked \(step.proposals) sizes")
            #expect(step.misses <= Self.mostComposerLayouts, "\(setup) \(step.name) laid out the composer \(step.misses) times")
        }
        window.watchdog.expectNoStall()
    }

    /// The session view inside nested stacks, each an HStack beside a narrow column holding a VStack under
    /// a header that wraps, as the workspace page and root window nest it. Each level multiplies the size
    /// requests reaching the composer; the composer answers them from one layout per width, so its text
    /// view is asked the same number of times at every depth. The control mounts the same stacks around a
    /// plain view, to tell the stacks' own cost from the composer's.
    @Test func nestingDepth() async throws {
        let draft = (0..<14).map { "Line \($0) of the message I am writing to the session" }.joined(separator: "\n")
        var textProposals: [Int] = []
        for control in [false, true] {
            for depth in 0...6 {
                let fixture = try TimelineScrollFixture(timeline: Self.timeline(items: 3), draft: draft, mountImmediately: false)
                defer { fixture.close() }
                fixture.mount { session in
                    AnyView(Nest(depth: depth, content: control ? AnyView(Color.gray.frame(height: 400)) : session))
                }
                _ = await fixture.settle(passes: 40) { false }
                let editor = control ? nil : try #require(HangWindow.findComposer(in: fixture.view))
                var worst = (hold: Duration.zero, step: "", proposals: 0, layouts: 0, requests: 0, misses: 0)
                var mostProposals = 0
                let clock = SuspendingClock()
                for step in 0..<6 {
                    ComposerTextMeasurement.proposals = 0
                    ComposerTextMeasurement.layouts = 0
                    ComposerSizeCounters.requests = 0
                    ComposerSizeCounters.misses = 0
                    let start = clock.now
                    if step < 3, let editor {
                        editor.insertText("x", replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
                    } else {
                        fixture.view.frame.size.width -= 7
                    }
                    fixture.view.layoutSubtreeIfNeeded()
                    let hold = start.duration(to: clock.now)
                    mostProposals = max(mostProposals, ComposerTextMeasurement.proposals)
                    if hold > worst.hold {
                        worst = (hold, step < 3 && editor != nil ? "type" : "resize", ComposerTextMeasurement.proposals,
                                 ComposerTextMeasurement.layouts, ComposerSizeCounters.requests, ComposerSizeCounters.misses)
                    }
                    #expect(ComposerSizeCounters.misses <= 3, "depth \(depth) step \(step) laid out the composer \(ComposerSizeCounters.misses) times")
                    await fixture.pump(.milliseconds(30))
                }
                print("NEST \(control ? "control" : "session") depth \(depth) longest hold=\(worst.hold) at \(worst.step)"
                      + " requests=\(worst.requests) misses=\(worst.misses) proposals=\(worst.proposals) layouts=\(worst.layouts)"
                      + " most proposals=\(mostProposals)")
                // Six levels still multiply the requests past 290,000 in one resize; each is answered from the
                // kept size, and the stacks alone take a tenth of the time.
                if !control {
                    textProposals.append(mostProposals)
                    #expect(worst.hold < (depth < 6 ? .milliseconds(200) : .seconds(1)), "depth \(depth) held \(worst.hold)")
                }
            }
        }
        // Stacks around the session add no measurements of the composer's text beyond the first one.
        #expect(textProposals.dropFirst().allSatisfy { $0 <= 2 }, "text sizes asked by depth: \(textProposals)")
    }

    static func timeline(items: Int) -> AgentTimeline {
        let prose = String(repeating: "The reader checks each module and records its result in the report. ", count: 12)
        let entries: [JSONValue] = (0..<items).map { i in
            let seq = JSONValue.number(Double(i))
            let item: JSONValue = i.isMultiple(of: 2)
                ? ["type": "user_message", "messageId": .string("m-\(i)"), "text": "Review the next module."]
                : ["type": "assistant_message", "messageId": .string("m-\(i)"),
                   "text": .string(i % 6 == 5 ? prose + "\n\n" + studyTable(columns: 4, rows: 6) : prose)]
            return ["seqStart": seq, "seqEnd": seq, "item": item]
        }
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "hang", "entries": .array(entries),
                            "startCursor": ["seq": 0], "endCursor": ["seq": .number(Double(max(items - 1, 0)))]])
        return timeline
    }
}

@MainActor final class HangWindow {
    struct Step {
        var name: String
        var hold: Duration
        var cpu: Duration
        var proposals: Int
        var layouts: Int
        var distinct: Int
        /// Sizes the stacks around the composer asked of it, and how many of those it laid out to answer.
        var requests: Int
        var misses: Int
        var top: [(String, Int)]
    }

    let chrome: ChromeWindow
    private let recorder: StallRecorder
    let watchdog = MainThreadWatchdog(limit: .seconds(1))
    private let clock = SuspendingClock()
    var steps: [Step] = []

    init(model: AppModel) {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        recorder = StallRecorder(directory: directory, tick: .milliseconds(25), heartbeatInterval: .milliseconds(25),
                                 reportTimes: [.seconds(1), .seconds(5), .seconds(10), .seconds(20), .seconds(30)])
        recorder.noteDestination(model.destination)
        recorder.start()
        chrome = ChromeWindow(model, dark: false, stallRecorder: recorder)
    }

    func close() {
        chrome.hosting.rootView = AnyView(EmptyView())
        chrome.frameView.layoutSubtreeIfNeeded()
        chrome.close()
        recorder.stop()
        watchdog.stop()
        try? FileManager.default.removeItem(at: recorder.directory)
    }

    /// Measure the action, layout and queued work on the main thread. Log elapsed time separately
    /// because the test task can resume late even when the composer has no layout work.
    @discardableResult
    func pass(_ name: String, action: () -> Void = {}) async -> Step {
        ComposerTextMeasurement.proposals = 0
        ComposerTextMeasurement.layouts = 0
        ComposerTextMeasurement.proposalLog = [:]
        ComposerSizeCounters.requests = 0
        ComposerSizeCounters.misses = 0
        watchdog.enter(name)
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let start = clock.now
        action()
        chrome.frameView.layoutSubtreeIfNeeded()
        let end = clock.now
        try? await Task.sleep(for: .milliseconds(10))
        let hold = max(start.duration(to: end), end.duration(to: clock.now) - .milliseconds(10))
        let cpu = Duration.nanoseconds(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart)
        let log = ComposerTextMeasurement.proposalLog ?? [:]
        ComposerTextMeasurement.proposalLog = nil
        let step = Step(name: name, hold: hold, cpu: cpu, proposals: ComposerTextMeasurement.proposals,
                        layouts: ComposerTextMeasurement.layouts, distinct: log.count,
                        requests: ComposerSizeCounters.requests, misses: ComposerSizeCounters.misses,
                        top: log.sorted { $0.value > $1.value }.prefix(8).map { ($0.key, $0.value) })
        steps.append(step)
        return step
    }

    func until(_ ready: () -> Bool) async -> Bool {
        for _ in 0..<600 {
            await pass("wait")
            if ready() { return true }
        }
        return false
    }

    func report(_ label: String) {
        for step in steps {
            print("HANG \(label) step \(step.name) hold=\(step.hold) cpu=\(step.cpu) proposals=\(step.proposals) layouts=\(step.layouts) distinct=\(step.distinct) requests=\(step.requests) misses=\(step.misses)")
        }
        if let worst = steps.max(by: { $0.hold < $1.hold }) {
            print("HANG \(label) longest \(worst.name) hold=\(worst.hold) proposals=\(worst.proposals) top=\(worst.top)")
        }
        if let most = steps.max(by: { $0.proposals < $1.proposals }) {
            print("HANG \(label) most proposals \(most.name) hold=\(most.hold) proposals=\(most.proposals) top=\(most.top)")
        }
        var phases: [String: Step] = [:]
        var order: [String] = []
        for step in steps {
            let phase = step.name.split(separator: " ").prefix(step.name.hasPrefix("after resize") ? 3 : 2).joined(separator: " ")
            let phaseKey = phase.split(separator: ".").first.map(String.init) ?? phase
            if phases[phaseKey] == nil { order.append(phaseKey) }
            if let held = phases[phaseKey], held.proposals >= step.proposals { continue }
            phases[phaseKey] = step
        }
        for key in order {
            if let step = phases[key] {
                print("HANG \(label) phase \(key) most proposals \(step.proposals) layouts=\(step.layouts) at \(step.name) hold=\(step.hold) top=\(step.top)")
            }
        }
        print("HANG \(label) stalls \(watchdog.stalls)")
    }

    func legacyScrollers() {
        for scroll in InboxConversationTests.scrollViews(in: chrome.hosting) where scroll.scrollerStyle != .legacy {
            scroll.scrollerStyle = .legacy
        }
        chrome.frameView.layoutSubtreeIfNeeded()
    }

    func composer() -> NSTextView? { Self.findComposer(in: chrome.hosting) }

    static func findComposer(in view: NSView) -> NSTextView? {
        if let text = view as? NSTextView, text.isEditable { return text }
        for child in view.subviews { if let found = findComposer(in: child) { return found } }
        return nil
    }

    /// The session's timeline: the tallest scroll view that is not the composer's.
    func timelineScroll() -> NSScrollView? {
        InboxConversationTests.scrollViews(in: chrome.hosting)
            .filter { !($0.documentView is NSTextView) && $0.bounds.width > 400 }
            .max { $0.bounds.height < $1.bounds.height }
    }

    /// A wheel or trackpad scroll event; positive points move toward the top. `phase` and `momentum`
    /// are Core Graphics scroll and momentum phases, zero for a mouse wheel.
    func wheel(_ scroll: NSScrollView, _ points: Int32, phase: Int64 = 0, momentum: Int64 = 0) {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: points, wheel2: 0, wheel3: 0)
        else { return }
        if phase != 0 || momentum != 0 {
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        }
        guard let event = NSEvent(cgEvent: cg) else { return }
        recorderAction()
        scroll.scrollWheel(with: event)
    }

    private func recorderAction() { recorder.action(.wheel) }
}

/// `depth` levels of an HStack beside a 4-point column, each holding a VStack under a header that wraps.
private struct Nest: View {
    let depth: Int
    let content: AnyView

    var body: some View {
        if depth == 0 {
            content
        } else {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    Text("Level \(depth): a header that wraps onto a second line when the pane is narrow").lineLimit(2)
                    AnyView(Nest(depth: depth - 1, content: content)).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(minWidth: 380)
                Text("\(depth)").frame(width: 4)
            }
        }
    }
}
