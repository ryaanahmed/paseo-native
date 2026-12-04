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

    @Test func theRowsHoldTheTreeTheProviderSubagentsAndWhatIsFinished() throws {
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
        let model = AppModel(testHosts: [local, remote])

        let rows = SessionWorkerList.make(model: model, serverId: local.id, parentIds: ["seat"])
        #expect(rows.children.map(\.agent.id) == ["newer", "grandchild", "older", "away"])
        #expect(rows.children.map(\.depth) == [0, 1, 0, 0])
        #expect(rows.children.map(\.hostTag) == [nil, nil, nil, "远程"])
        #expect(rows.providerSubagents.map(\.sub.id) == ["task-1", "task-2"])
        // The idle direct child, the failed one on the other host, and the completed provider subagent; not the
        // idle grandchild.
        #expect(rows.finishedChildren.map(\.agent.id) == ["older", "away"])
        #expect(rows.finishedCount == 3)

        // Read without its task following, the list makes its rows as they are read.
        let list = SessionWorkerList()
        #expect(list.followed == nil)
        #expect(list.rows(model: model, serverId: local.id, parentIds: ["seat"]) == rows)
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
        #expect(await eventually { list.followed?.children.map(\.agent.id) == ["child"] })

        // A session that is no worker of these sessions changes: the rows are derived again and are the same.
        nonisolated(unsafe) var redrawn = false
        withObservationTracking { _ = list.rows(model: model, serverId: host.id, parentIds: ["seat"]) } onChange: { redrawn = true }
        host.setAgent(Self.session("unrelated", status: "idle"))
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!redrawn)

        // A worker finishing changes its row.
        host.setAgent(Self.session("child", parent: "seat", status: "idle", time: 1))
        #expect(await eventually { list.followed?.finishedCount == 1 })

        // Other sessions' rows are made fresh until the task follows them.
        #expect(list.rows(model: model, serverId: host.id, parentIds: ["unrelated"]).children.isEmpty)

        popover.cancel()
        #expect(await eventually { list.followed == nil })
    }
}
