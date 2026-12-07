import Foundation
import UIKit
import Testing
@testable import PaseoKit
@testable import PaseoUI

@Suite(.serialized) @MainActor struct EnergyWorkTests {
    @Test func workspaceStatusUsesItsSessionsOwnTurns() throws {
        let model = try SidebarTestFixture.model(projects: 1)
        let host = try #require(model.hosts.first)
        let parent = "p0-w0-s0"
        host.agents["child"] = try #require(Agent(["id": "child", "status": "running",
            "labels": ["paseo.parent-agent-id": .string(parent)]]))
        host.agents["grandchild"] = try #require(Agent(["id": "grandchild", "status": "idle",
            "attentionReason": "permission", "labels": ["paseo.parent-agent-id": "child"]]))
        host.agents["running"] = try #require(Agent(["id": "running", "workspaceId": "p0-w1", "status": "running"]))
        host.agents["archived"] = try #require(Agent(["id": "archived", "status": "running", "archivedAt": "2026-01-01T00:00:00Z"]))
        let rows = model.groups.flatMap(\.rows)
        let idle = try #require(rows.first { $0.agent.workspaceId == "p0-w0" })
        let running = try #require(rows.first { $0.agent.workspaceId == "p0-w1" })
        #expect(idle.bucket == .done)
        #expect(running.bucket == .running)
    }

    @Test func runningRingStopsWhenDisabledAndDetached() async throws {
        let scene = try await layoutTestScene()
        let window = UIWindow(windowScene: scene)
        let view = SpinningRingView()
        window.addSubview(view)
        func spins() -> Bool { view.layer.sublayers?.contains { $0.animation(forKey: "spin") != nil } == true }
        #expect(spins())
        view.animating = false
        #expect(!spins())
        view.animating = true
        #expect(spins())
        view.removeFromSuperview()
        #expect(!spins())
    }
}
