import Foundation
import Testing
@testable import PaseoKit

/// A watched session's children arrive on their own subscription and stay out of the directory the sidebar reads.
@Suite @MainActor struct ChildSessionTests {
    @Test func childUpdatesStayOutOfTheDirectory() throws {
        let host = HostStore(offer: .direct(serverId: "children-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "测试", clientId: "test", appVersion: "test")
        host.childSessionSubscriptions["seat"] = "sub-children"
        #expect(host.childSessionParent(forSubscription: "sub-children") == "seat")
        #expect(host.childSessionParent(forSubscription: "sub-directory") == nil)

        host.applyChildSessionUpdate(["subscriptionId": "sub-children", "kind": "upsert",
                                      "agent": ["id": "w", "status": "running", "labels": ["paseo.parent-agent-id": "seat"]]])
        #expect(host.childSessions["seat"]?["w"]?.status == .running)
        #expect(host.agents["w"] == nil)

        // A background agent is not listed, and an archived child leaves the list and the pending archives.
        host.applyChildSessionUpdate(["subscriptionId": "sub-children", "kind": "upsert",
                                      "agent": ["id": "b", "status": "running", "background": true,
                                                "labels": ["paseo.parent-agent-id": "seat"]]])
        #expect(host.childSessions["seat"]?["b"] == nil)
        host.pendingArchive.insert("w")
        host.applyChildSessionUpdate(["subscriptionId": "sub-children", "kind": "upsert",
                                      "agent": ["id": "w", "status": "idle", "archivedAt": "2026-12-03T09:00:00Z",
                                                "labels": ["paseo.parent-agent-id": "seat"]]])
        #expect(host.childSessions["seat"]?["w"] == nil)
        #expect(host.pendingArchive.isEmpty)
    }
}

/// Every child on a host, kept as a summary for the sidebar's counts.
@Suite @MainActor struct ChildSummaryTests {
    @Test func summariesFollowTheSubscriptionAndKeepOnlyChildren() throws {
        let host = HostStore(offer: .direct(serverId: "summary-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "测试", clientId: "test", appVersion: "test")
        host.childSummarySubscriptionId = "sub-all"
        host.applyChildSummaryUpdate(["subscriptionId": "sub-all", "kind": "upsert",
                                      "agent": ["id": "w", "status": "running", "labels": ["paseo.parent-agent-id": "seat"]]])
        #expect(host.childSummaries["w"] == ChildSessionSummary(id: "w", parentAgentId: "seat", status: .running, bucket: .running))
        #expect(host.agents["w"] == nil)

        // A top-level session and a daemon background agent are not children the sidebar counts.
        host.applyChildSummaryUpdate(["subscriptionId": "sub-all", "kind": "upsert", "agent": ["id": "seat", "status": "running"]])
        host.applyChildSummaryUpdate(["subscriptionId": "sub-all", "kind": "upsert",
                                      "agent": ["id": "b", "status": "running", "background": true,
                                                "labels": ["paseo.parent-agent-id": "seat"]]])
        #expect(host.childSummaries.keys.sorted() == ["w"])

        // The worker finishes unread, then leaves the active set.
        host.applyChildSummaryUpdate(["subscriptionId": "sub-all", "kind": "upsert",
                                      "agent": ["id": "w", "status": "closed", "requiresAttention": true, "attentionReason": "finished",
                                                "labels": ["paseo.parent-agent-id": "seat"]]])
        #expect(host.childSummaries["w"]?.bucket == .attention)
        host.pendingArchive.insert("w")
        host.applyChildSummaryUpdate(["subscriptionId": "sub-all", "kind": "remove", "agentId": "w"])
        #expect(host.childSummaries.isEmpty)
        #expect(host.pendingArchive.isEmpty)
    }
}
