import AppKit
import Darwin
import SwiftUI
import Testing
@testable import PaseoUI
@testable import PaseoKit

@Suite(.serialized, .timeLimit(.minutes(2))) @MainActor struct DailyUsePerformanceTests {
    private let clock = ContinuousClock()
    private let sampleRounds = 20
    private let cadence = Duration.milliseconds(100)

    @Test func bootstrapAndOpen() async throws {
        try #require(AppDefaults.isTesting)
        for total in [5_000, 30_000] {
            // Normal open requests a 40-item tail. A daemon advertising whole turns
            // can return a single long turn even though the request's item limit is 40.
            for wholeTurn in [false, true] {
                let fixture = try DailyUseDaemon(id: "daily-open", historySize: total, wholeTurns: wholeTurn)
                let host = makeHost(fixture)
                defer { host.stop() }
                let model = makeModel([host])
                let surface = Surface(model)
                defer { surface.close() }
                await surface.layout()

                let connectCPU = try MainThreadCPU.read()
                host.start()
                try await wait(surface) { host.agents.count == 13 && host.workspaces.count == 420 }
                let directoryCPU = try MainThreadCPU.read() - connectCPU
                let hello = try #require(await fixture.helloAt)
                let directoryWall = milliseconds(hello.duration(to: .now))
                try await wait(surface) { host.state == .connected }
                let connectedWall = milliseconds(hello.duration(to: .now))
                // Child summaries have their own read and can arrive after the host is ready.
                try await wait(surface) { host.childSummaries.count == 200 }
                let requests = await fixture.counts
                #expect(requests["fetch_workspaces_request"] == 3)
                // One directory page, then two pages of the host-wide child read (13 sessions and 200 workers).
                #expect(requests["fetch_agents_request"] == 3)
                #expect(host.projects.count == 12)
                print("DAILY bootstrap helloToDirectoryMS=\(format(directoryWall)) helloToConnectedMS=\(format(connectedWall)) mainThreadMS=\(format(directoryCPU)) workspacePages=3 agentPages=1 workspaces=420 agents=13 backgroundExcluded=200")

                let ref = AgentRef(serverId: host.id, agentId: "agent-0")
                let before = try MainThreadCPU.read()
                let started = clock.now
                let trace = ContentTrace()
                defer { trace.stop() }
                trace.begin(ref, cachedRows: 0)
                model.open(ref)
                let expected = wholeTurn ? total : 40
                try await wait(surface) { host.timelines[ref.agentId]?.isLoaded == true }
                #expect(host.timelines[ref.agentId]?.rows.count == expected)
                #expect(await fixture.timelineEntriesServed == expected)
                #expect(host.timelines.loadError(ref.agentId) == nil)
                try await wait(surface) { trace.layout != nil && surface.editor != nil }
                let published = try #require(trace.published)
                let firstContent = try #require(trace.layout)
                #expect(published.instant <= firstContent.instant)
                print("DAILY open total=\(total) wholeTurn=\(wholeTurn) entries=\(expected) reduced=\(host.timelines[ref.agentId]?.rows.count ?? 0) toPublishedMS=\(format(milliseconds(started.duration(to: published.instant)))) toContentLayoutMS=\(format(milliseconds(started.duration(to: firstContent.instant)))) mainThreadToPublishMS=\(format(published.cpu - before)) mainThreadThroughLayoutMS=\(format(firstContent.cpu - before))")

                // Compare an equivalent page's decoding and main-actor reduction without a view.
                // Each measurement starts from pre-encoded payload bytes.
                let payload = try DailyUseDaemon.history(0..<expected, wholeTurn: wholeTurn)
                let decode = try await Task.detached {
                    let start = ContinuousClock.now
                    let parsed = try JSONValue.parse(payload)
                    return (parsed, start.duration(to: .now))
                }.value
                var timeline = AgentTimeline()
                let reduce = clock.measure { timeline.applyPage(decode.0) }
                #expect(timeline.rows.count == expected)
                print("DAILY page total=\(total) wholeTurn=\(wholeTurn) entries=\(expected) bytes=\(payload.utf8.count) decodeMS=\(format(milliseconds(decode.1))) reduceMS=\(format(milliseconds(reduce)))")
            }
        }
    }

    @Test func switchStreamTypeAndIdle() async throws {
        try #require(AppDefaults.isTesting)
        let primary = try DailyUseDaemon(id: "daily-primary", historySize: 5_000)
        let peer = try DailyUseDaemon(id: "daily-peer", historySize: 5_000)
        let spare = try DailyUseDaemon(id: "daily-spare", historySize: 5_000)
        let host = makeHost(primary)
        let other = makeHost(peer)
        let idleHost = makeHost(spare)
        let hosts = [host, other, idleHost]
        defer { hosts.forEach { $0.stop() } }
        let model = makeModel(hosts)
        let surface = Surface(model)
        defer { surface.close() }
        hosts.forEach { $0.start() }
        try await wait(surface) { hosts.allSatisfy { $0.state == .connected } }

        let first = AgentRef(serverId: host.id, agentId: "agent-0")
        let second = AgentRef(serverId: host.id, agentId: "agent-1")
        for ref in [first, second] {
            model.open(ref)
            try await wait(surface) { host.timelines[ref.agentId]?.isLoaded == true }
            await host.loadFullTimeline(ref.agentId)
            try #require(host.timelines[ref.agentId]?.rows.count == 5_000)
            await surface.layout()
        }
        let workspace = try #require(model.currentWorkspace)
        #expect(model.tabs(workspace).contains(.agent(first.agentId)))
        #expect(model.tabs(workspace).contains(.agent(second.agentId)))

        var switchTimes: [Double] = []
        var selectionTimes: [Double] = []
        var switchCPU = 0.0
        let trace = ContentTrace()
        defer { trace.stop() }
        for i in 0..<12 {
            let ref = i.isMultiple(of: 2) ? first : second
            try #require(host.timelines[ref.agentId]?.isLoaded == true)
            trace.begin(ref, cachedRows: 5_000)
            let before = try MainThreadCPU.read()
            let start = clock.now
            model.select(.agent(ref.agentId), in: workspace)
            selectionTimes.append(milliseconds(start.duration(to: .now)))
            try await wait(surface) { trace.layout != nil }
            try #require(model.selectedTab(workspace) == .agent(ref.agentId))
            let content = try #require(trace.layout)
            switchTimes.append(milliseconds(start.duration(to: content.instant)))
            switchCPU += content.cpu - before
        }
        print("DAILY switch samples=12 cachedRowsPerSession=5000 medianMS=\(format(percentile(switchTimes, 0.5))) p95MS=\(format(percentile(switchTimes, 0.95))) medianSelectionMS=\(format(percentile(selectionTimes, 0.5))) meanMainThreadMS=\(format(switchCPU / 12))")

        trace.stop()
        model.open(first)
        await surface.layout()
        // Simulate the subscriptions a second consumer could hold. The measured view
        // tree has only one active AgentView, as the native workspace tabs do.
        for i in 1..<13 { host.openTimeline("agent-\(i)") }
        for i in 0..<7 { other.openTimeline("agent-\(i)") }
        try await wait(surface) {
            (0..<13).allSatisfy { host.timelines["agent-\($0)"]?.isLoaded == true }
                && (0..<7).allSatisfy { other.timelines["agent-\($0)"]?.isLoaded == true }
        }
        await surface.layout()

        // The editor receives the same NSTextView change callback as ordinary typing.
        // Reset any fixture draft left by a previous run before sampling.
        try await wait(surface) { surface.editor != nil }
        let editor = try #require(surface.editor)
        editor.string = ""
        editor.didChangeText()
        await surface.layout()
        try #require(model.composerDrafts[first.agentId] == nil)

        try await stream("unviewed", surface: surface, first: (host, primary), second: (other, peer),
                         base: 5_000, includeViewed: false)
        try await stream("viewed", surface: surface, first: (host, primary), second: (other, peer),
                         base: 5_000 + sampleRounds)
        try await stream("typing", surface: surface, first: (host, primary), second: (other, peer),
                         base: 5_000 + 2 * sampleRounds, typing: (editor, model))

        // Isolate the sidebar/whole-window response to directory traffic from text-only events.
        let status = try DailyUseDaemon.push("agent_update", ["agent": DailyUseDaemon.agent(1, pool: primary.id, status: "idle")])
        let workspaceUpdate = try DailyUseDaemon.push("workspace_update",
            ["workspace": DailyUseDaemon.workspace(419, pool: primary.id, title: "Renamed workspace")])
        for (name, frame) in [("status", status), ("workspace", workspaceUpdate)] {
            resetBodies()
            let cpu = try MainThreadCPU.read()
            let start = clock.now
            await primary.deliver(frame)
            if name == "status" {
                try await wait(surface) { host.agents["agent-1"]?.status == .idle }
            } else {
                try await wait(surface) { host.workspaces["workspace-419"]?.title == "Renamed workspace" }
            }
            await surface.layout()
            print("DAILY directoryUpdate kind=\(name) wallMS=\(format(milliseconds(start.duration(to: .now)))) mainThreadMS=\(format(try MainThreadCPU.read() - cpu)) \(bodyReport())")
        }

        // Let the draft debounce and SwiftUI settle before observing a quiet interval.
        try await Task.sleep(for: .milliseconds(500))
        await surface.layout()
        let before = await primary.counts
        resetBodies()
        let idleCPU = try MainThreadCPU.read()
        let idleStart = clock.now
        try await Task.sleep(for: .seconds(16))
        let idleElapsed = milliseconds(idleStart.duration(to: .now)) / 1_000
        let idleRate = (try MainThreadCPU.read() - idleCPU) / idleElapsed
        let after = await primary.counts
        let wirePings = (after["wirePing"] ?? 0) - (before["wirePing"] ?? 0)
        let sessionPings = (after["ping"] ?? 0) - (before["ping"] ?? 0)
        let heartbeats = (after["client_heartbeat"] ?? 0) - (before["client_heartbeat"] ?? 0)
        #expect(hosts.allSatisfy { $0.state == .connected })
        #expect(wirePings > 0 && sessionPings > 0 && heartbeats > 0)
        print("DAILY idle seconds=\(format(idleElapsed)) mainThreadMSPerSecond=\(format(idleRate)) primaryWirePings=\(wirePings) primarySessionPings=\(sessionPings) primaryHeartbeats=\(heartbeats) \(bodyReport())")
    }

    private func stream(_ name: String, surface: Surface, first: (HostStore, DailyUseDaemon),
                        second: (HostStore, DailyUseDaemon), base: Int, includeViewed: Bool = true,
                        typing: (MacComposerEditor, AppModel)? = nil) async throws {
        // Stage the bytes up front. Only the consumer's wire decoding and handling
        // belong in the stream interval.
        func batches(_ indices: Range<Int>, start: Int) throws -> [[WireFrame]] {
            try (0..<sampleRounds).map { round in
                try indices.map { index in
                    try DailyUseDaemon.push("agent_stream", [
                        "agentId": .string("agent-\(index)"), "epoch": "fixture",
                        "seq": .number(Double(start + round + 1)), "subscriptionId": "timeline",
                        "event": ["type": "timeline", "item": ["type": "assistant_message", "text": " More output."]],
                    ])
                }
            }
        }
        let primaryBatches = try batches((includeViewed ? 0 : 1)..<13, start: base)
        // The viewed timeline skipped the unviewed-only burst and has its own cursor.
        let viewedBase = try #require(first.0.timelines["agent-0"]?.endSeq)
        let viewedBatches = try batches(0..<1, start: viewedBase)
        let peerBatches = try batches(0..<7, start: base)

        resetBodies()
        let cpu = try MainThreadCPU.read()
        let start = clock.now
        var latencies: [Double] = []
        for round in 0..<sampleRounds {
            let firstFrames = includeViewed ? viewedBatches[round] + Array(primaryBatches[round].dropFirst()) : primaryBatches[round]
            await first.1.deliver(firstFrames)
            await second.1.deliver(peerBatches[round])
            if let (editor, model) = typing {
                let editStart = clock.now
                let updated = String(repeating: "a", count: round + 1)
                editor.insertText("a", replacementRange: NSRange(location: round, length: 0))
                try await wait(surface) { model.composerDrafts["agent-0"] == updated }
                latencies.append(milliseconds(editStart.duration(to: .now)))
            }
            try await clock.sleep(until: start + cadence * (round + 1))
        }
        let end = base + sampleRounds
        try await wait(surface) {
            (1..<13).allSatisfy { first.0.timelines["agent-\($0)"]?.endSeq == end }
                && (0..<7).allSatisfy { second.0.timelines["agent-\($0)"]?.endSeq == end }
                && first.0.timelines["agent-0"]?.endSeq == viewedBase + (includeViewed ? sampleRounds : 0)
        }
        await surface.layout()
        let seconds = milliseconds(start.duration(to: .now)) / 1_000
        let rate = (try MainThreadCPU.read() - cpu) / seconds
        print("DAILY stream kind=\(name) agents=\(includeViewed ? 20 : 19) frames=\((includeViewed ? 20 : 19) * sampleRounds) seconds=\(format(seconds)) mainThreadMSPerSecond=\(format(rate)) \(bodyReport())")
        if !latencies.isEmpty {
            print("DAILY typing samples=\(latencies.count) medianDraftMS=\(format(percentile(latencies, 0.5))) p95DraftMS=\(format(percentile(latencies, 0.95)))")
        }
    }

    private func makeHost(_ fixture: DailyUseDaemon) -> HostStore {
        let host = HostStore(offer: .direct(serverId: fixture.id, endpoint: "localhost:1", useTls: false, password: nil),
                             label: fixture.id, clientId: "daily-use-test", appVersion: "test")
        host.openConnection = { _, hello in
            let connection = DaemonConnection(channel: fixture)
            try await connection.handshake(hello: hello, expectedServerId: fixture.id)
            return connection
        }
        return host
    }

    private func makeModel(_ hosts: [HostStore]) -> AppModel {
        let model = AppModel(testHosts: hosts)
        model.grouping = .project
        model.sort = .updated
        model.hostFilter = nil
        AppDefaults.store.set(false, forKey: "explorer.visible")
        AppDefaults.store.set([], forKey: "sidebar.collapsed")
        AppDefaults.store.set(TimelineDetail.collapseTurns.rawValue, forKey: "timelineDetail")
        AppDefaults.store.set(true, forKey: "autoExpandReasoning")
        return model
    }

    private func wait(_ surface: Surface, _ predicate: () -> Bool) async throws {
        let deadline = clock.now + .seconds(15)
        while !predicate(), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
            surface.hosting.layoutSubtreeIfNeeded()
        }
        try #require(predicate())
    }

    private func resetBodies() {
        DailyUseBodyCounters.counts = .init()
        SidebarLayoutCounters.groupCount = 0
        SidebarLayoutCounters.rowCount = 0
    }

    private func bodyReport() -> String {
        let counts = DailyUseBodyCounters.counts ?? .init()
        DailyUseBodyCounters.counts = nil
        return "rootBodies=\(counts.root) workspaceBodies=\(counts.workspace) sidebarGroupBodies=\(SidebarLayoutCounters.groupCount) sidebarRowBodies=\(SidebarLayoutCounters.rowCount) composerBodies=\(counts.composer) composerTaskBodies=\(counts.composerTasks)"
    }

    private func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    private func format(_ value: Double) -> String { String(format: "%.2f", value) }

    private func percentile(_ samples: [Double], _ fraction: Double) -> Double {
        samples.sorted()[Int((Double(samples.count) * fraction).rounded(.up)) - 1]
    }
}

// Observe the app's existing first-content layout marker. No renderer or scroll
// implementation is swapped for the test.
@MainActor private final class ContentTrace {
    struct Sample {
        let instant: ContinuousClock.Instant
        let cpu: Double
    }

    private(set) var published: Sample?
    private(set) var layout: Sample?

    func begin(_ ref: AgentRef, cachedRows: Int) {
        published = nil
        layout = nil
        SessionSwitchTrace.testObserver = { [weak self] stage in
            guard stage == "historyPublished" || stage == "contentGeometry" else { return }
            let instant = ContinuousClock.now
            guard let cpu = try? MainThreadCPU.read() else { return }
            let sample = Sample(instant: instant, cpu: cpu)
            if stage == "historyPublished" { self?.published = sample }
            else { self?.layout = sample }
        }
        SessionSwitchTrace.begin(ref.agentId, cachedRows: cachedRows)
    }

    func stop() { SessionSwitchTrace.testObserver = nil }
}

@MainActor private final class Surface {
    private let window: NSWindow
    let hosting: NSHostingView<AnyView>

    init(_ model: AppModel) {
        let frame = NSRect(x: 0, y: 0, width: 1320, height: 880)
        window = offscreenWindow(contentRect: frame, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        hosting = NSHostingView(rootView: AnyView(RootView().environment(model)))
        hosting.sizingOptions = []
        window.contentView = hosting
        hosting.frame = frame
    }

    func layout() async {
        await Task.yield()
        hosting.layoutSubtreeIfNeeded()
    }

    var editor: MacComposerEditor? {
        func find(_ view: NSView) -> MacComposerEditor? {
            if let editor = view as? MacComposerEditor { return editor }
            for child in view.subviews {
                if let editor = find(child) { return editor }
            }
            return nil
        }
        return find(hosting)
    }

    func close() {
        window.contentView = nil
        window.close()
    }
}

@MainActor private enum MainThreadCPU {
    // Unlike elapsed time, this excludes async waits and work on the connection actor.
    // It includes AppKit and any other work the test process runs on the main thread.
    static func read() throws -> Double {
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        try #require(result == KERN_SUCCESS)
        return Double(info.user_time.seconds + info.system_time.seconds) * 1_000
            + Double(info.user_time.microseconds + info.system_time.microseconds) / 1_000
    }
}
