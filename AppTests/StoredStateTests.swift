import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

@MainActor @Suite struct SessionDisplayCachesTests {
    private func ref(_ index: Int) -> AgentRef { AgentRef(serverId: "host", agentId: "agent-\(index)") }

    /// Opening one session more than a host keeps drops the least recent one's reading position and display
    /// cache together; the most recent keep theirs.
    @Test func oneSessionPastTheLimitEvictsTheLeastRecentReadingPosition() {
        let caches = SessionDisplayCaches()
        let limit = SessionDisplayCaches.limitPerHost
        var reading: [TimelineReadingState] = []
        var display: [DisplayItemCache] = []
        for i in 0..<limit {
            reading.append(caches.readingState(for: ref(i)))
            display.append(caches.cache(for: ref(i)))
        }
        // Revisiting the oldest makes the second the least recent.
        #expect(caches.readingState(for: ref(0)) === reading[0])

        _ = caches.readingState(for: ref(limit))
        #expect(caches.readingState(for: ref(0)) === reading[0])
        for i in 2..<limit {
            #expect(caches.readingState(for: ref(i)) === reading[i])
            #expect(caches.cache(for: ref(i)) === display[i])
        }
        #expect(caches.readingState(for: ref(1)) !== reading[1])
        #expect(caches.cache(for: ref(1)) !== display[1])
    }

    /// The display caches keep every session whose timeline its host still keeps, so returning to one
    /// takes in what changed instead of building every display item again. Sessions are opened one
    /// after another as the main window opens them; a host keeps the open session and the most recently
    /// closed `HostStore.closedTimelinesKept`, and sessions on another host do not push them out.
    @Test func displayCachesKeepTheSessionsTheirHostKeeps() {
        let timeline = longMixedSession(turns: 840)
        let caches = SessionDisplayCaches()
        func host(_ id: String) -> HostStore {
            HostStore(offer: .direct(serverId: id, endpoint: "localhost:1", useTls: false, password: nil),
                      label: id, clientId: "test", appVersion: "test")
        }
        let hosts = [host("a"), host("b")]
        var shown: (host: HostStore, id: String)?
        func open(_ host: HostStore, _ id: String) {
            let ref = AgentRef(serverId: host.id, agentId: id)
            if host.timelines[id] == nil { host.timelines[id] = timeline }
            _ = caches.readingState(for: ref)
            _ = caches.cache(for: ref).items(host.timelines[id], lastTurnActive: false, collapse: true, separateReasoning: true)
            host.openTimeline(id)
            if let shown { shown.host.closeTimeline(shown.id) }
            shown = (host, id)
        }
        /// The sessions a host keeps a timeline for that the display caches dropped.
        func dropped() -> [String] {
            hosts.flatMap { host in
                (0..<12).map { "s-\($0)" }.filter { host.timelines[$0] != nil && !caches.holds(AgentRef(serverId: host.id, agentId: $0)) }
                    .map { host.id + "/" + $0 }
            }
        }

        // Nine sessions on one host: it keeps all nine, the one open and eight closed.
        for i in 0...HostStore.closedTimelinesKept { open(hosts[0], "s-\(i)") }
        #expect(hosts[0].timelines["s-0"] != nil)
        #expect(dropped().isEmpty, "display caches dropped \(dropped()) while the host kept their timelines")

        // Returning to the first: the rows its display items walk.
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        open(hosts[0], "s-0")
        TimelineScrollMetrics.active = nil
        print("RETENTION return to the ninth most recent session: displayRows=\(metrics.count(of: "displayRows")) of \(timeline.rows.count) live rows")
        #expect(metrics.count(of: "displayRows") == 0, "rows walked on return \(metrics.count(of: "displayRows"))")

        // Sessions on a second host leave the first host's kept sessions in place.
        for i in 0..<6 { open(hosts[1], "s-\(i)") }
        #expect(dropped().isEmpty, "display caches dropped \(dropped()) while the host kept their timelines")
        // More sessions on the first host than it keeps: the least recent go from both.
        for i in 9..<12 { open(hosts[0], "s-\(i)") }
        #expect(dropped().isEmpty, "display caches dropped \(dropped()) while the host kept their timelines")
        #expect(hosts[0].timelines["s-1"] == nil)
        #expect(!caches.holds(AgentRef(serverId: "a", agentId: "s-1")))
    }

    @Test func theModelsReadingPositionIsTheCachedOne() {
        let model = AppModel(testHosts: [])
        let first = model.readingState(for: ref(0))
        #expect(model.readingState(for: ref(0)) === first)
        #expect(model.sessionDisplayCaches.readingState(for: ref(0)) === first)
    }
}

@MainActor @Suite struct NavigationDefaultsTests {
    private func storedDestination() -> Destination? {
        AppDefaults.store.data(forKey: "destination").flatMap { try? JSONDecoder().decode(Destination.self, from: $0) }
    }

    /// Several page and tab changes in a row encode and write once, after they stop; quitting or going to the
    /// background writes what is still waiting at once, and the cancelled debounce writes nothing more.
    @Test func navigationIsWrittenOnceAfterChangesStopAndAtOnceOnQuit() async throws {
        let model = AppModel(testHosts: [])
        try await Task.sleep(for: .milliseconds(500))
        let before = model.navigationWrites

        model.destination = .newChat
        model.destination = .projects
        model.tabState["host:workspace"] = WorkspaceTabState()
        #expect(model.navigationWrites == before)
        try await Task.sleep(for: .milliseconds(600))
        #expect(model.navigationWrites == before + 1)
        #expect(storedDestination() == .projects)

        // The app delegate's quit and the scene leaving the screen flush through the same call.
        model.destination = .history
        model.flushPendingWrites()
        #expect(model.navigationWrites == before + 2)
        #expect(storedDestination() == .history)
        try await Task.sleep(for: .milliseconds(600))
        #expect(model.navigationWrites == before + 2)

        model.destination = .projects
        model.setAppVisible(false)
        #expect(model.navigationWrites == before + 3)
        #expect(storedDestination() == .projects)
        model.setAppVisible(true)
    }
}
