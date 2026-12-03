import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The subagent pill selects and counts a session's children as the stock client does.
@Suite struct SessionChildrenTests {
    static func session(_ id: String, parent: String? = nil, parentServer: String? = nil, status: String = "idle",
                        created: String = "2026-12-03T08:00:00Z", extra: [String: JSONValue] = [:]) -> Agent {
        var labels: [String: JSONValue] = [:]
        if let parent { labels["paseo.parent-agent-id"] = .string(parent) }
        if let parentServer { labels["paseo.parent-server-id"] = .string(parentServer) }
        var raw: [String: JSONValue] = ["id": .string(id), "status": .string(status), "createdAt": .string(created), "labels": .object(labels)]
        raw.merge(extra) { _, new in new }
        return Agent(.object(raw))!
    }

    @Test func selectsChildrenAndLeavesOutArchivedBackgroundAndPendingArchive() {
        let agents = [
            Self.session("seat"),
            Self.session("w1", parent: "seat", created: "2026-12-03T08:01:00Z"),
            Self.session("w2", parent: "seat", created: "2026-12-03T08:02:00Z"),
            Self.session("w1a", parent: "w1"),
            Self.session("archived", parent: "seat", extra: ["archivedAt": "2026-12-03T09:00:00Z"]),
            Self.session("background", parent: "seat", extra: ["background": true]),
            Self.session("archiving", parent: "seat"),
            Self.session("other", parent: "someone-else"),
        ]
        let hosts = [
            SessionChildren.HostSessions(serverId: "a", agents: agents, pendingArchive: ["archiving"]),
            // A child on another host names the parent's host; one without that label belongs to its own host.
            SessionChildren.HostSessions(serverId: "b", agents: [Self.session("remote", parent: "seat", parentServer: "a"),
                                                                 Self.session("local-to-b", parent: "seat")], pendingArchive: []),
        ]
        let children = SessionChildren.descendants(of: "seat", on: "a", hosts: hosts)
        #expect(children.map(\.agent.id) == ["w2", "w1", "w1a", "remote"])
        #expect(children.map(\.depth) == [0, 0, 1, 0])
        #expect(children.last?.serverId == "b")
    }

    /// A child the directory and a watched-children read both report is listed once.
    @Test func childReportedTwiceIsListedOnce() {
        let worker = Self.session("w", parent: "seat", status: "running")
        let hosts = [SessionChildren.HostSessions(serverId: "a", agents: [Self.session("seat"), worker, worker], pendingArchive: [])]
        #expect(SessionChildren.descendants(of: "seat", on: "a", hosts: hosts).map(\.agent.id) == ["w"])
    }

    /// The owner's case: a seat with eight workers running and one failed shows "8 running, 1 failed".
    @Test func countsByLatestTurn() throws {
        var children = (1...8).map { Self.session("run\($0)", parent: "seat", status: "running") }
        children.append(Self.session("err", parent: "seat", status: "error"))
        children.append(Self.session("closed", parent: "seat", status: "closed"))
        // Idle with background work still going: the turn ended, so it is not working.
        children.append(Self.session("idle", parent: "seat", extra: ["backgroundWork": ["count": 2]]))
        children.append(Self.session("asking", parent: "seat", status: "running",
                                     extra: ["pendingPermissions": [["id": "p", "name": "Bash"]]]))
        let provider = try #require(ProviderSubagent(["id": "s", "parentAgentId": "seat", "status": "running"]))
        let counts = SessionChildren.Counts(children: children, providerSubagents: [provider])
        #expect(counts == SessionChildren.Counts(working: 9, failed: 1, needsInput: 1, total: 13))
    }
}
