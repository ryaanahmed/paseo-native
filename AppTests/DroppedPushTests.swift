import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

@MainActor @Suite(.timeLimit(.minutes(1))) struct DroppedPushTests {
    private static func statusPush(_ index: Int, pool: String) throws -> WireFrame {
        try DailyUseDaemon.push("agent_update", ["agent": DailyUseDaemon.agent(1, pool: pool, status: index.isMultiple(of: 2) ? "idle" : "running")])
    }

    private func waitUntil(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !(await predicate()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await predicate())
    }

    /// Blocks the main thread, as a long layout pass does, while other threads keep running.
    private func holdMainThread(seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    /// Takes what the stream holds now, up to `count` values.
    private func take(_ count: Int, from connection: DaemonConnection) async -> [JSONValue] {
        var iterator = connection.events.makeAsyncIterator()
        var out: [JSONValue] = []
        for _ in 0..<count { if let value = await iterator.next() { out.append(value) } }
        return out
    }

    /// A flood past the buffer leaves exactly one marker in the stream, however many pushes were dropped, until
    /// the reader acknowledges it; a drop after that queues a new one.
    @Test func aFloodOfDropsQueuesOneMarkerUntilAcknowledged() async throws {
        let fixture = try DailyUseDaemon(id: "drop-stream", historySize: 1)
        let connection = DaemonConnection(channel: fixture, eventBufferLimit: 4)
        try await connection.handshake(hello: HelloOptions(clientId: "test", password: nil, appVersion: "test", capabilities: [:]),
                                       expectedServerId: fixture.id)
        let marker = DaemonConnection.droppedPushesMarker

        await fixture.deliver(try (0..<20).map { try Self.statusPush($0, pool: fixture.id) })
        try await Task.sleep(for: .milliseconds(300))
        await fixture.deliver(try (20..<40).map { try Self.statusPush($0, pool: fixture.id) })
        try await Task.sleep(for: .milliseconds(300))
        #expect(await take(4, from: connection).filter { $0 == marker }.count == 1)

        await connection.acknowledgeDroppedPushes()
        await fixture.deliver(try (40..<60).map { try Self.statusPush($0, pool: fixture.id) })
        try await Task.sleep(for: .milliseconds(300))
        #expect(await take(4, from: connection).filter { $0 == marker }.count == 1)
        await connection.close()
    }

    /// The store falls behind (the main thread is held) while 60 pushes arrive for a buffer of 4. Once it catches
    /// up it reads the session directory again, once.
    @Test func aDropMakesTheStoreReadTheDirectoryOnce() async throws {
        let fixture = try DailyUseDaemon(id: "drop-store", historySize: 1)
        let host = HostStore(offer: .direct(serverId: fixture.id, endpoint: "localhost:1", useTls: false, password: nil),
                             label: fixture.id, clientId: "drop-test", appVersion: "test")
        host.openConnection = { _, hello in
            let connection = DaemonConnection(channel: fixture, eventBufferLimit: 4)
            try await connection.handshake(hello: hello, expectedServerId: fixture.id)
            return connection
        }
        defer { host.stop() }
        host.start()
        try await waitUntil { host.state == .connected }
        // The connect's own reads (the directory and the child summaries) settle first.
        try await Task.sleep(for: .milliseconds(500))
        let before = await fixture.counts["fetch_agents_request"] ?? 0

        await fixture.deliver(try (0..<60).map { try Self.statusPush($0, pool: fixture.id) })
        // Hold the main thread so the connection queues and drops while the store cannot read.
        holdMainThread(seconds: 0.5)

        try await waitUntil { (await fixture.counts["fetch_agents_request"] ?? 0) == before + 1 }
        try await Task.sleep(for: .milliseconds(500))
        #expect(await fixture.counts["fetch_agents_request"] == before + 1)
        #expect(host.agents["agent-1"] != nil)
    }

    private static func agent(_ id: String, updatedAt: String, title: String = "Session") -> Agent {
        Agent(["id": .string(id), "provider": "codex", "status": "idle", "title": .string(title),
               "createdAt": "2026-12-03T14:00:00Z", "updatedAt": .string(updatedAt)])!
    }

    /// The re-read repairs a stale session, keeps one a push made newer during the read, removes one the daemon no
    /// longer lists, and keeps one that arrived during the read.
    @Test func theRereadRepairsStaleSessionsWithoutUndoingNewerPushes() {
        let current = [
            "stale": Self.agent("stale", updatedAt: "2026-12-03T15:00:00Z", title: "Old"),
            "pushed": Self.agent("pushed", updatedAt: "2026-12-03T15:10:00Z", title: "Newer"),
            "gone": Self.agent("gone", updatedAt: "2026-12-03T15:00:00Z"),
            "arrived": Self.agent("arrived", updatedAt: "2026-12-03T15:10:00Z"),
        ]
        let fetched = [
            "stale": Self.agent("stale", updatedAt: "2026-12-03T15:05:00Z", title: "Renamed"),
            "pushed": Self.agent("pushed", updatedAt: "2026-12-03T15:05:00Z", title: "Older"),
            "new": Self.agent("new", updatedAt: "2026-12-03T15:05:00Z"),
        ]
        let next = HostStore.directoryAfterReread(current: current, fetched: fetched,
                                                  heldBeforeRead: ["stale", "pushed", "gone"])
        #expect(Set(next.keys) == ["stale", "pushed", "arrived", "new"])
        #expect(next["stale"]?.title == "Renamed")
        #expect(next["pushed"]?.title == "Newer")
    }
}
