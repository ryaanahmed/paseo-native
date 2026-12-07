import AppKit
import Security
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

@Suite(.serialized) @MainActor struct StallPhaseTests {
    private func recorder(capturesSessionOpen: Bool = false) -> StallRecorder {
        let directory = FileManager.default.temporaryDirectory.appending(path: "stall-phase-\(UUID().uuidString)")
        return StallRecorder(directory: directory, tick: .milliseconds(10), heartbeatInterval: .milliseconds(20),
                             reportTimes: [.milliseconds(100)], capturesSessionOpen: capturesSessionOpen)
    }

    /// Poll the written file synchronously so the recorder has to work with the main queue blocked.
    private func nextStall(_ recorder: StallRecorder) throws -> (StallLine, Int) {
        let stop = SuspendingClock.now + .seconds(3)
        while SuspendingClock.now < stop {
            let text = (try? String(contentsOf: recorder.file, encoding: .utf8)) ?? ""
            for line in text.split(separator: "\n").reversed() {
                let data = Data(line.utf8)
                if let record = try? JSONDecoder().decode(StallLine.self, from: data),
                   record.kind == .stall {
                    return (record, data.count)
                }
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        throw CocoaError(.fileReadUnknown)
    }

    private func stall(capturesSessionOpen: Bool = false, after mark: (StallRecorder) -> Void) throws -> StallLine {
        let recorder = recorder(capturesSessionOpen: capturesSessionOpen)
        defer {
            recorder.stop()
            try? FileManager.default.removeItem(at: recorder.directory)
        }
        mark(recorder)
        recorder.start()
        return try nextStall(recorder).0
    }

    @Test func launchMarksReachTheFile() throws {
        let phases: [LaunchPhases.Phase] = [.appInit, .hosts, .keychainLoad, .keychainRead, .hostsLoaded, .modelBuilt, .rootLayout]
        for phase in phases {
            let line = try stall { recorder in
                recorder.beginLaunch(at: .now)
                for step in phases {
                    recorder.launch(step)
                    if step == phase { break }
                    if step == .keychainRead {
                        recorder.launch(.keychainReadDone)
                        recorder.keychainLoaded()
                    }
                }
            }
            #expect(line.launch?.split(separator: " ").first == Substring(phase.rawValue))
            #expect((line.launch?.utf8.count ?? 0) < 80)
        }
    }

    @Test func delayedKeychainReadIsVisibleBeforeItReturns() throws {
        let recorder = recorder()
        defer {
            recorder.stop()
            try? FileManager.default.removeItem(at: recorder.directory)
        }
        recorder.beginLaunch(at: .now)
        recorder.launch(.hosts)
        recorder.launch(.keychainLoad)
        recorder.start()

        var duringRead: StallLine?
        let account = "private-fixture-account"
        _ = Keychain.read(account, service: "unused-test-service", launch: recorder) { _, _ in
            duringRead = try? nextStall(recorder).0
            return errSecItemNotFound
        }
        recorder.keychainLoaded()

        let field = try #require(duringRead?.launch)
        let parts = field.split(separator: " ")
        #expect(parts.first == "keychainRead")
        let metrics = try #require(parts.last).split(separator: "/").compactMap { Int($0) }
        try #require(metrics.count == 3)
        #expect(metrics[0] == 1)
        #expect(metrics[1] >= 80)
        #expect(metrics[2] >= metrics[1])
        #expect(!field.contains(account))
        print("STALLPHASE delayed read \(field)")
    }

    @Test func sessionMarksReachTheFile() throws {
        let host = "phase-host"
        let agent = "phase-agent"
        let click = try stall(capturesSessionOpen: true) { _ in SessionOpenPhases.begin(host: host, agent: agent, at: .now, footprintMB: 70) }
        #expect(click.open?.hasPrefix("click - ") == true)

        let request = try #require(SessionOpenPhases.request(host: host, agent: agent, kind: .coldTail))
        let phases: [(SessionOpenPhases.Phase, () -> Void)] = [
            (.request, {}),
            (.decode, { SessionOpenPhases.decoded(request, bytes: 4096, entries: 40, duration: .milliseconds(2)) }),
            (.reduce, { SessionOpenPhases.reduced(request) }),
            (.publish, { SessionOpenPhases.published(request, revision: 1) }),
            (.display, {
                if let display = SessionOpenPhases.display(host: host, agent: agent, revision: 1) {
                    SessionOpenPhases.displayed(display)
                }
            }),
            (.geometry, {
                if let display = SessionOpenPhases.display(host: host, agent: agent, revision: 1) {
                    SessionOpenPhases.geometry(display)
                }
            }),
        ]
        for (phase, mark) in phases {
            let line = try stall(capturesSessionOpen: true) { _ in mark() }
            let field = try #require(line.open)
            #expect(field.hasPrefix("\(phase.rawValue) coldTail "))
            #expect(field.utf8.count < 120)
            if phase != .request { #expect(field.contains("4096/40/1")) }
        }
        #expect(SessionOpenPhases.snapshot()?.marks == 7)
    }

    @Test func aSupersededRequestCannotMarkTheNextOpen() throws {
        let host = "phase-host"
        let agent = "phase-agent"
        SessionOpenPhases.begin(host: host, agent: agent, at: .now, footprintMB: 70)
        let old = try #require(SessionOpenPhases.request(host: host, agent: agent, kind: .afterCursor))
        SessionOpenPhases.begin(host: host, agent: agent, at: .now, footprintMB: 80)
        let current = try #require(SessionOpenPhases.request(host: host, agent: agent, kind: .full))
        SessionOpenPhases.decoded(old, bytes: 9999, entries: 50, duration: .milliseconds(32))
        SessionOpenPhases.reduced(old)
        let line = try stall(capturesSessionOpen: true) { _ in
            DispatchQueue.global().async {
                SessionOpenPhases.decoded(current, bytes: 1234, entries: 20, duration: .milliseconds(3))
            }
        }
        #expect(line.open?.hasPrefix("decode full 1234/20/1 ") == true)
        #expect(line.open?.hasSuffix(" 3") == true)
        #expect(SessionOpenPhases.snapshot()?.marks == 3)
    }

    @Test func aSeatsWheelStallKeepsThePreviousTimelineBreadcrumb() throws {
        let line = try stall { recorder in
            recorder.noteDestination(.agent(AgentRef(serverId: "fixture", agentId: "session")))
            recorder.noteTimeline(session: "session", displayItems: 26, mountedRange: 0..<26, followingBottom: true)
            recorder.noteDestination(.seats)
            recorder.action(.wheel)
        }
        #expect(line.page == "seats")
        #expect(line.session == nil)
        #expect(line.timelineSession == "session")
        #expect(line.displayItems == 26)
        #expect(line.followingBottom == true)
        #expect(line.lastAction == .wheel)
        #expect(line.counts == StallCounts())
    }

    @Test func theFirstRootLayoutIsRecordedOffscreen() async throws {
        let recorder = recorder()
        recorder.beginLaunch(at: .now)
        let model = AppModel(launch: recorder)
        let before = try stall { recorder in
            recorder.beginLaunch(at: .now)
            _ = AppModel(launch: recorder)
        }
        #expect(before.launch?.hasPrefix("modelBuilt ") == true)

        let frame = NSRect(x: 0, y: 0, width: 1320, height: 880)
        let window = offscreenWindow(contentRect: frame, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: RootView(stallRecorder: recorder).environment(model))
        view.sizingOptions = []
        window.contentView = view
        view.frame = frame
        defer {
            recorder.stop()
            try? FileManager.default.removeItem(at: recorder.directory)
            window.contentView = nil
            window.close()
        }

        struct StoredHost: Encodable { let label: String; let offer: PairingOffer }
        let fixture = StoredHost(label: "Slow read host", offer: .direct(serverId: "slow-read-host", endpoint: "localhost:1",
                                                                        useTls: false, password: nil))
        let data = try JSONEncoder().encode([fixture])
        let (samples, readStarted) = AsyncStream<(SuspendingClock.Instant, Bool)>.makeStream()
        let load = Task {
            await model.loadSavedHosts { account, launch in
                Keychain.read(account, service: "unused-test-service", launch: launch) { _, out in
                    readStarted.yield((.now, Thread.isMainThread))
                    readStarted.finish()
                    Thread.sleep(forTimeInterval: 2)
                    out?.pointee = data as CFData
                    return errSecSuccess
                }
            }
        }

        var pending = samples.makeAsyncIterator()
        let (start, readOnMainThread) = try #require(await pending.next())
        let (probeAt, hostsWereEmpty) = await Task { @MainActor in
            (SuspendingClock.now, model.hosts.isEmpty)
        }.value
        let responseTime = start.duration(to: probeAt)
        #expect(!readOnMainThread)
        #expect(responseTime <= .milliseconds(100))
        #expect(hostsWereEmpty)
        for _ in 0..<5 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.hosts.isEmpty)
        await load.value
        #expect(model.host(fixture.offer.serverId)?.label == fixture.label)

        recorder.start()
        let recorded = try nextStall(recorder)
        let field = try #require(recorded.0.launch)
        let parts = field.split(separator: " ")
        try #require(parts.count == 3)
        #expect(parts[0] == "rootLayout")
        let marks = parts[1].split(separator: "/").compactMap { Int($0) }
        try #require(marks.count == 4)
        #expect(marks[2] <= marks[3]) // Model built before first layout.
        #expect(marks[3] < marks[1])  // First layout before saved hosts were applied.
        let keychain = parts[2].split(separator: "/").compactMap { Int($0) }
        try #require(keychain.count == 3)
        #expect(keychain[0] == 1)
        #expect(keychain[1] >= 2_000)
        #expect(keychain[2] >= keychain[1])
        print("STALLPHASE root \(field) mainActorResponse=\(responseTime) lineBytes=\(recorded.1)")
    }

    @Test(arguments: [8, 1000]) func aColdOpenWritesSevenMarks(historySize: Int) async throws {
        let peer = try DailyUseDaemon(id: "phase-open-\(historySize)", historySize: historySize)
        let host = HostStore(offer: .direct(serverId: peer.id, endpoint: "localhost:1", useTls: false, password: nil),
                             label: peer.id, clientId: "stall-phase", appVersion: "test")
        host.openConnection = { _, hello in
            let connection = DaemonConnection(channel: peer)
            try await connection.handshake(hello: hello, expectedServerId: peer.id)
            return connection
        }
        let model = AppModel(testHosts: [host])
        model.destination = .inbox
        let frame = NSRect(x: 0, y: 0, width: 1320, height: 880)
        let window = offscreenWindow(contentRect: frame, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: RootView().environment(model))
        view.sizingOptions = []
        window.contentView = view
        view.frame = frame
        defer {
            window.contentView = nil
            window.close()
            host.stop()
        }
        host.start()
        let connectBy = SuspendingClock.now + .seconds(15)
        while host.agents["agent-0"] == nil, SuspendingClock.now < connectBy {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(host.agents["agent-0"] != nil)
        let ref = AgentRef(serverId: host.id, agentId: "agent-0")
        model.openRow(ref)

        let geometryBy = SuspendingClock.now + .seconds(10)
        while SessionOpenPhases.snapshot()?.phase != .geometry, SuspendingClock.now < geometryBy {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        let rows = min(40, historySize)
        #expect(await peer.timelineEntriesServed == rows)
        #expect(host.timelines["agent-0"]?.rows.count == rows)
        let snapshot = try #require(SessionOpenPhases.snapshot())
        #expect(snapshot.phase == .geometry)
        #expect(snapshot.marks == 7)
        let line = try stall(capturesSessionOpen: true) { _ in }
        let field = try #require(line.open)
        #expect(field.hasPrefix("geometry coldTail "))
        #expect(field.contains("/\(rows)/1 "))
        #expect(field.utf8.count < 120)
        let parts = field.split(separator: " ")
        try #require(parts.count == 7)
        let times = parts[3].split(separator: "/").compactMap { Int($0) }
        #expect(times.count == 6 && times == times.sorted())
        let footprints = parts[4].split(separator: "/").compactMap { Int($0) }
        #expect(footprints.count == 2 && footprints.allSatisfy { $0 > 0 })
        print("STALLPHASE cold open history=\(historySize) received=\(rows) marks=\(snapshot.marks) \(field)")
        if historySize == 1000 {
            let active = try #require(host.timelines[ref.agentId])
            let anchor = try #require(active.rows.first?.id)
            let frozen = try #require(active.window(around: anchor))
            model.destination = .inbox
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let reading = model.readingState(for: ref)
            reading.historyWindow = frozen
            reading.anchor = TimelineReadingAnchor(id: anchor, top: 16)
            reading.hasPosition = true
            reading.atBottom = false
            reading.restoreOnNextAppearance = true
            model.openRow(ref)
            let fullBy = SuspendingClock.now + .seconds(10)
            while SuspendingClock.now < fullBy {
                view.layoutSubtreeIfNeeded()
                let open = SessionOpenPhases.snapshot()?.line(at: .now) ?? ""
                if open.hasPrefix("geometry full "), open.contains("/1000/1 ") { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let full = try stall(capturesSessionOpen: true) { _ in }
            #expect(full.open?.hasPrefix("geometry full ") == true)
            #expect(full.open?.contains("/1000/1 ") == true)
            #expect(await peer.timelineEntriesServed == 1040)
            print("STALLPHASE reopened frozen history \(full.open ?? "-")")
        }
    }
}
