import Foundation
import Observation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// Whether something that read what `read` reads would be redrawn by `write`: observation tracking registers the
/// reads, and the write either notifies it or not.
@MainActor func notifies(reading read: () -> Void, after write: () -> Void) -> Bool {
    nonisolated(unsafe) var changed = false
    withObservationTracking { read() } onChange: { changed = true }
    write()
    return changed
}

/// Polls a condition the main actor's tasks make true, for up to two seconds.
@MainActor func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

/// A write to one session notifies only what read that session.
@MainActor struct AgentObservationTests {
    static func host() -> HostStore {
        HostStore(offer: .direct(serverId: "observe-test", endpoint: "localhost:1", useTls: false, password: nil),
                  label: "test", clientId: "test", appVersion: "test")
    }

    static func agent(_ id: String, _ fields: [String: JSONValue] = [:]) -> Agent {
        var raw: [String: JSONValue] = ["id": .string(id), "cwd": "/test/project", "status": "idle", "title": .string(id)]
        raw.merge(fields) { _, new in new }
        return Agent(.object(raw))!
    }

    @Test func aWriteToOneSessionDoesNotRedrawAReaderOfAnother() {
        let host = Self.host()
        host.setAgent(Self.agent("a"))
        host.setAgent(Self.agent("b"))

        #expect(!notifies(reading: { _ = host.agent("b") }, after: { host.setAgent(Self.agent("a", ["status": "running"])) }))
        #expect(notifies(reading: { _ = host.agent("b") }, after: { host.setAgent(Self.agent("b", ["status": "running"])) }))
        #expect(host.agent("b")?.status == .running)

        // Through the app model, as the views read it.
        let model = AppModel(testHosts: [host])
        let b = AgentRef(serverId: host.id, agentId: "b")
        #expect(!notifies(reading: { _ = model.agent(b) }, after: { host.setAgent(Self.agent("a", ["title": "renamed"])) }))
        // A session arriving or leaving elsewhere leaves it alone too.
        #expect(!notifies(reading: { _ = model.agent(b) }, after: { host.setAgent(Self.agent("c")) }))
        #expect(!notifies(reading: { _ = model.agent(b) }, after: { host.removeAgent("c") }))
    }

    @Test func anEqualRecordNotifiesNothing() {
        let host = Self.host()
        host.setAgent(Self.agent("a"))
        host.setAgent(Self.agent("b"))

        #expect(!notifies(reading: { _ = host.agents }, after: { host.setAgent(Self.agent("a")) }))
        #expect(!notifies(reading: { _ = host.agent("a") }, after: { host.setAgent(Self.agent("a")) }))
        // Assigning the whole directory, as the directory read at connect does, writes only what differs.
        let same = host.agents
        #expect(!notifies(reading: { _ = host.agents }, after: { host.agents = same }))
        var next = same
        next["b"] = Self.agent("b", ["status": "running"])
        #expect(!notifies(reading: { _ = host.agent("a") }, after: { host.agents = next }))
        #expect(host.agent("b")?.status == .running)
        // The in-place write tests and the debug replay use keeps the per-session value in step.
        #expect(notifies(reading: { _ = host.agent("a") }, after: { host.agents["a"] = Self.agent("a", ["title": "x"]) }))
        #expect(host.agent("a")?.title == "x")
    }

    /// The running-session refresh applies its answers together, by the same rule as one snapshot: a held session
    /// is updated, a new one is added only in a workspace the host shows, and background or archived ones are not.
    @Test func aBatchOfSnapshotsIsAcceptedAsOneAtATimeWouldBe() {
        let host = Self.host()
        host.setAgent(Self.agent("held"))
        host.setAgent(Self.agent("other"))
        host.workspaces["w"] = Workspace(["id": "w", "projectId": "p", "workspaceDirectory": "/test/project"])!
        var arrived: [String] = []
        host.onSessionArrived = { arrived.append($0.id) }

        let batch = [Self.agent("held", ["status": "running", "title": "renamed"]),
                     Self.agent("new", ["workspaceId": "w"]),
                     Self.agent("elsewhere", ["workspaceId": "unknown"]),
                     Self.agent("worker", ["workspaceId": "w", "background": .bool(true)]),
                     Self.agent("archived", ["workspaceId": "w", "archivedAt": "2026-12-04T09:00:00Z"])]
        #expect(!notifies(reading: { _ = host.agent("other") }, after: { host.acceptAgentSnapshots(batch) }))
        #expect(host.agent("held")?.status == .running)
        #expect(Set(host.agents.keys) == ["held", "other", "new"])
        #expect(Set(arrived) == ["held", "new"])

        // The same answers again change nothing.
        #expect(!notifies(reading: { _ = host.agents }, after: { host.acceptAgentSnapshots(batch) }))
    }

    @Test func aReaderLearnsWhenItsSessionArrivesAndLeaves() {
        let host = Self.host()
        #expect(notifies(reading: { _ = host.agent("late") }, after: { host.setAgent(Self.agent("late")) }))
        #expect(host.agent("late") != nil)
        #expect(notifies(reading: { _ = host.agent("late") }, after: { host.removeAgent("late") }))
        #expect(host.agent("late") == nil)
        #expect(host.agents["late"] == nil)
        // A session leaving through a whole-directory assignment notifies its reader the same way.
        host.setAgent(Self.agent("gone"))
        #expect(notifies(reading: { _ = host.agent("gone") }, after: { host.agents = [:] }))
        #expect(host.agent("gone") == nil)
    }

    /// The Dock badge and menu bar count are derived once per change while the main window holds the loop. A
    /// session update that leaves the count as it was redraws neither.
    @Test func theWaitingCountIsDerivedOncePerChange() async {
        let host = Self.host()
        host.setAgent(Self.agent("idle"))
        host.setAgent(Self.agent("asks", ["attentionReason": "permission"]))
        let model = AppModel(testHosts: [host])
        #expect(model.waitingCount == nil)
        #expect(model.waitingSessionCount == 1)

        let window = Task { await model.runWaitingCount() }
        #expect(await eventually { model.waitingCount == 1 })
        // The loop derives again after the write; the count is unchanged, so its reader is not redrawn.
        nonisolated(unsafe) var redrawn = false
        withObservationTracking { _ = model.waitingSessionCount } onChange: { redrawn = true }
        host.setAgent(Self.agent("idle", ["title": "renamed"]))
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!redrawn)
        host.setAgent(Self.agent("done", ["requiresAttention": .bool(true), "attentionReason": "completed"]))
        #expect(await eventually { model.waitingCount == 2 })

        // With no main window open the count is read as it is now.
        window.cancel()
        #expect(await eventually { model.waitingCount == nil })
        #expect(model.waitingSessionCount == 2)
    }
}
