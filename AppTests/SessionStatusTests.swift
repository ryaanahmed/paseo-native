import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// Status marks come from each session's latest turn, not from the background work it leaves running.
@Suite @MainActor struct SessionStatusTests {
    @Test func workspaceMarkFollowsItsSessionsNotTheDaemonsWorkspaceStatus() throws {
        let host = HostStore(offer: .direct(serverId: "status-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "测试", clientId: "test", appVersion: "test")
        // The daemon reports the workspace as running because a background shell is still going.
        let workspace = try #require(Workspace(["id": "w", "status": "running", "workspaceDirectory": "/test/w"]))
        #expect(host.statusBucket(of: workspace) == .done)

        host.agents["seat"] = try #require(Agent(["id": "seat", "workspaceId": "w", "status": "idle", "requiresAttention": true,
                                                 "attentionReason": "finished", "backgroundWork": ["count": 2]]))
        #expect(host.statusBucket(of: workspace) == .attention)

        host.agents["seat"] = try #require(Agent(["id": "seat", "workspaceId": "w", "status": "running"]))
        #expect(host.statusBucket(of: workspace) == .running)

        // A worker dispatched from the seat is background work of the seat, not a session of the row.
        host.agents["seat"] = try #require(Agent(["id": "seat", "workspaceId": "w", "status": "idle"]))
        host.agents["worker"] = try #require(Agent(["id": "worker", "workspaceId": "w", "status": "running",
                                                   "labels": ["paseo.parent-agent-id": "seat"]]))
        #expect(host.statusBucket(of: workspace) == .done)
    }
}
