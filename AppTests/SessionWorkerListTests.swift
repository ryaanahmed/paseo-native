import Foundation
import Observation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// A worker list's rows are derived once per change while the list is on screen, and its view only draws them.
@Suite(.serialized) @MainActor struct SessionWorkerListTests {
    static func host(_ id: String, label: String) -> HostStore {
        HostStore(offer: .direct(serverId: id, endpoint: "localhost:1", useTls: false, password: nil),
                  label: label, clientId: "test", appVersion: "test")
    }

    static func session(_ id: String, parent: String? = nil, parentServer: String? = nil, status: String = "running",
                        time: Double = 0) -> Agent {
        var labels: [String: JSONValue] = [:]
        if let parent { labels["paseo.parent-agent-id"] = .string(parent) }
        if let parentServer { labels["paseo.parent-server-id"] = .string(parentServer) }
        return Agent(["id": .string(id), "cwd": "/test/project", "title": .string(id), "status": .string(status),
                      "labels": .object(labels), "createdAt": .string(Date(timeIntervalSince1970: time).ISO8601Format())])!
    }

    @Test func activeAndFinishedWorkersKeepTheirOwnTrees() async throws {
        let local = Self.host("workers-local", label: "本机")
        let remote = Self.host("workers-remote", label: "远程")
        local.setAgent(Self.session("seat"))
        local.setAgent(Self.session("older", parent: "seat", status: "idle", time: 1))
        local.setAgent(Self.session("newer", parent: "seat", time: 2))
        local.setAgent(Self.session("grandchild", parent: "newer", status: "idle", time: 3))
        remote.setAgent(Self.session("away", parent: "seat", parentServer: "workers-local", status: "error", time: 0))
        local.providerSubagents["seat"] = [
            try #require(ProviderSubagent(["id": "task-1", "parentAgentId": "seat", "status": "running"])),
            try #require(ProviderSubagent(["id": "task-2", "parentAgentId": "seat", "status": "completed"])),
        ]
        local.setAgent(SessionChildrenTests.session("waiting", parent: "seat", status: "idle",
                                                   created: "1970-01-01T00:00:05Z",
                                                   extra: ["pendingPermissions": [["id": "permission"]]]))
        local.setAgent(Self.session("active-descendant", parent: "older", time: 4))
        local.setAgent(Self.session("finished-descendant", parent: "older", status: "closed", time: 5))
        let model = AppModel(testHosts: [local, remote])

        let rows = await SessionWorkerList.make(model: model, serverId: local.id, parentIds: ["seat"])
        #expect(rows.active.children.map(\.agent.id) == ["waiting", "newer", "active-descendant"])
        #expect(rows.active.children.map(\.depth) == [0, 0, 0])
        #expect(rows.finished.children.map(\.agent.id) == ["grandchild", "older", "finished-descendant", "away"])
        #expect(rows.finished.children.map(\.depth) == [0, 0, 1, 0])
        #expect(rows.finished.children.map(\.hostTag) == [nil, nil, nil, "远程"])
        #expect(rows.active.providerSubagents.map(\.sub.id) == ["task-1"])
        #expect(rows.finished.providerSubagents.map(\.sub.id) == ["task-2"])
        #expect(rows.finishedChildren.map(\.agent.id) == ["older", "away"])
        #expect(rows.finishedCount == 5)
        #expect(rows.canArchiveFinished)
    }

    @Test func archiveFinishedSendsTheClosedChildToItsOwningHost() async throws {
        let daemon = try DailyUseDaemon(id: "workers-archive", historySize: 0)
        let remote = Self.host(daemon.id, label: "Remote")
        remote.openConnection = { _, hello in
            let connection = DaemonConnection(channel: daemon)
            try await connection.handshake(hello: hello, expectedServerId: daemon.id)
            return connection
        }
        defer { remote.stop() }
        remote.start()
        try #require(await eventually { remote.agents["agent-1"] != nil })

        let local = Self.host("workers-parent", label: "Local")
        local.setAgent(Self.session("parent"))
        remote.setAgent(Self.session("closed-child", parent: "parent", parentServer: local.id, status: "closed"))
        remote.setAgent(Self.session("running-child", parent: "parent", parentServer: local.id))
        let model = AppModel(testHosts: [local, remote])
        let rows = await SessionWorkerList.make(model: model, serverId: local.id, parentIds: ["parent"])
        try #require(rows.canArchiveFinished)

        await SessionWorkerList.archiveFinished(rows, model: model, host: local)

        #expect(await daemon.archivedAgentIds == ["closed-child"])
        let remaining = await SessionWorkerList.make(model: model, serverId: local.id, parentIds: ["parent"])
        #expect(remaining.active.children.map(\.agent.id) == ["running-child"])
        #expect(remaining.finishedCount == 0)
    }

    @Test func theRowsFollowChangesAndASessionElsewhereRedrawsNothing() async throws {
        let host = Self.host("workers-follow", label: "本机")
        host.setAgent(Self.session("seat"))
        host.setAgent(Self.session("child", parent: "seat", time: 1))
        host.setAgent(Self.session("unrelated"))
        let model = AppModel(testHosts: [host])
        let list = SessionWorkerList()
        let popover = Task { await list.follow(model: model, serverId: host.id, parentIds: ["seat"]) }
        defer { popover.cancel() }
        #expect(await eventually { list.followed?.active.children.map(\.agent.id) == ["child"] })

        // A session that is no worker of these sessions changes: the rows are derived again and are the same.
        nonisolated(unsafe) var redrawn = false
        withObservationTracking { _ = list.followed } onChange: { redrawn = true }
        host.setAgent(Self.session("unrelated", status: "idle"))
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!redrawn)

        // A worker finishing changes its row.
        host.setAgent(Self.session("child", parent: "seat", status: "idle", time: 1))
        #expect(await eventually { list.followed?.finished.children.map(\.agent.id) == ["child"] })
        #expect(list.followed?.active.children.isEmpty == true)

        popover.cancel()
        #expect(await eventually { list.followed == nil })
    }
}
