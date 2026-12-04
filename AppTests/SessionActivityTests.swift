import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The sidebar row's second line: which rows get one, what it counts, and how a collapsed workspace sums.
/// The row counts running and waiting workers only, and an inbox seat's row counts none.
@Suite struct SessionActivityTests {
    static func session(_ id: String, _ extra: [String: JSONValue] = [:]) -> Agent {
        var raw: [String: JSONValue] = ["id": .string(id), "status": "idle"]
        raw.merge(extra) { _, new in new }
        return Agent(.object(raw))!
    }

    static func child(_ id: String, of parent: String, _ status: AgentStatus, _ bucket: StatusBucket,
                      parentServer: String? = nil) -> ChildSessionSummary {
        ChildSessionSummary(id: id, parentAgentId: parent, parentServerId: parentServer, status: status, bucket: bucket)
    }

    static func activity(_ session: Agent, _ workers: [String: SessionChildren.Counts], tasks: Int = 0) -> SessionActivity {
        SessionActivity.of(session, serverId: "a", workerCounts: workers, providerSubagents: [], backgroundTasks: tasks)
    }

    @Test func countsEachParentsDirectChildrenByState() {
        let hosts = [
            SessionChildren.HostSummaries(serverId: "a", summaries: [
                Self.child("w1", of: "engine", .running, .running),
                Self.child("w2", of: "engine", .running, .running),
                Self.child("w3", of: "engine", .error, .failed),
                Self.child("w4", of: "engine", .closed, .attention),
                Self.child("w5", of: "engine", .closed, .done),
                Self.child("w6", of: "engine", .running, .needsInput),
                Self.child("archiving", of: "engine", .running, .running),
                Self.child("t1", of: "tooling", .running, .running),
            ], pendingArchive: ["archiving"]),
            // A child on another host counts under the parent's host.
            SessionChildren.HostSummaries(serverId: "b", summaries: [Self.child("remote", of: "engine", .running, .running, parentServer: "a")],
                                          pendingArchive: []),
        ]
        let index = SessionChildren.countsByParent(hosts)
        // The finished workers, read or not, count only in the total.
        #expect(index["a|engine"] == SessionChildren.Counts(working: 3, failed: 1, needsInput: 1, total: 7))
        #expect(index["a|tooling"] == SessionChildren.Counts(working: 1, total: 1))
        #expect(index["b|engine"] == nil)
    }

    @Test func onlySessionsWithWorkersTasksOrAQuestionGetASecondLine() {
        let workers = ["a|engine": SessionChildren.Counts(working: 8, failed: 1, total: 9)]
        #expect(Self.activity(Self.session("quiet"), workers).isEmpty)
        #expect(!Self.activity(Self.session("engine"), workers).isEmpty)
        #expect(!Self.activity(Self.session("tasks"), workers, tasks: 2).isEmpty)
        // The row shows running and waiting workers only: failed and finished ones leave it without a line.
        #expect(Self.activity(Self.session("engine"), workers).workers == SessionChildren.Counts(working: 8, total: 8))
        let settled = ["a|app": SessionChildren.Counts(failed: 2, total: 19)]
        #expect(Self.activity(Self.session("app"), settled).isEmpty)
        let asking = ["a|app": SessionChildren.Counts(needsInput: 1, total: 4)]
        #expect(Self.activity(Self.session("app"), asking).workers == SessionChildren.Counts(needsInput: 1, total: 1))

        let waiting = Self.activity(Self.session("ustad", ["status": "running",
            "pendingPermissions": [["id": "p", "name": "Bash", "title": "allow merge?"]]]), workers)
        #expect(waiting.question == "allow merge?")
        // Waiting without the request in the snapshot still asks; the line then says only that input is needed.
        #expect(Self.activity(Self.session("asks", ["attentionReason": "permission", "requiresAttention": true]), workers).question == "")
        // A finished session is not waiting.
        #expect(Self.activity(Self.session("done", ["requiresAttention": true, "attentionReason": "finished"]), workers).question == nil)
    }

    @Test func providerSubagentsCountWithTheSessionsWorkers() throws {
        let running = try #require(ProviderSubagent(["id": "s1", "parentAgentId": "engine", "status": "running"]))
        let failed = try #require(ProviderSubagent(["id": "s2", "parentAgentId": "engine", "status": "failed"]))
        let activity = SessionActivity.of(Self.session("engine"), serverId: "a", workerCounts: [:],
                                          providerSubagents: [running, failed], backgroundTasks: 0)
        #expect(activity.workers == SessionChildren.Counts(working: 1, total: 1))
    }

    @Test func collapsedWorkspaceSumsItsSessions() {
        let workers = ["a|s1": SessionChildren.Counts(working: 2, total: 2),
                       "a|s2": SessionChildren.Counts(failed: 1, needsInput: 1, total: 4)]
        let s1 = Self.activity(Self.session("s1"), workers, tasks: 1)
        let s2 = Self.activity(Self.session("s2", ["status": "running", "pendingPermissions": [["id": "p", "title": "deploy?"]]]),
                               workers, tasks: 3)
        let sum = SessionActivity.sum([s1, s2, Self.activity(Self.session("s3"), workers)])
        #expect(sum.workers == SessionChildren.Counts(working: 2, needsInput: 1, total: 3))
        #expect(sum.backgroundTasks == 4)
        #expect(sum.question == "deploy?")
        #expect(SessionActivity.sum([Self.activity(Self.session("x"), workers)]).isEmpty)
    }

    /// The labels in the sidebar's status order, and the total when no state has a count. No label anywhere counts
    /// failed workers.
    @Test func workerLabelNamesEachStateOrTheTotal() {
        let counts = SessionChildren.Counts(working: 8, failed: 1, needsInput: 2, total: 12)
        #expect(WorkerCountsLabel.segments(counts).map(\.bucket) == [.needsInput, .running])
        #expect(WorkerCountsLabel.segments(counts.runningAndWaiting).map(\.bucket) == [.needsInput, .running])
        #expect(WorkerCountsLabel.segments(SessionChildren.Counts(failed: 3, total: 4)).isEmpty)
        #expect(!WorkerCountsLabel.text(SessionChildren.Counts(failed: 3, total: 4)).contains("3"))
    }

    /// The host's sessions and child summaries feed the index the sidebar reads.
    @Test @MainActor func modelIndexHoldsOnlySessionsWithActivity() {
        let host = HostStore(offer: .direct(serverId: "a", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "测试", clientId: "test", appVersion: "test")
        host.childSummaries["w"] = Self.child("w", of: "engine", .running, .running)
        host.childSummaries["x"] = Self.child("x", of: "engine", .error, .failed)
        host.agents["engine"] = Self.session("engine")
        host.agents["quiet"] = Self.session("quiet")
        let model = AppModel(testHosts: [host])
        model.hostFilter = nil
        let index = model.sidebarActivityIndex()
        #expect(index["a|engine"]?.workers == SessionChildren.Counts(working: 1, total: 1))
        // A session with nothing underneath has no entry, so its row has one line.
        #expect(index["a|quiet"] == nil)
    }

    /// A session the inbox lists as a seat shows no worker line, only its own question; other sessions keep theirs.
    @Test @MainActor func inboxSeatsShowNoWorkerLine() async throws {
        let host = HostStore(offer: .direct(serverId: "a", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "测试", clientId: "test", appVersion: "test")
        host.agents["engine"] = Self.session("engine")
        host.agents["ustad"] = Self.session("ustad", ["status": "running",
            "pendingPermissions": [["id": "p", "name": "Bash", "title": "allow merge?"]]])
        host.agents["zed"] = Self.session("zed")
        for (id, parent) in [("e1", "engine"), ("u1", "ustad"), ("z1", "zed")] {
            host.childSummaries[id] = Self.child(id, of: parent, .running, .running)
        }
        let model = AppModel(testHosts: [host])
        model.hostFilter = nil
        let plugin = FakeInboxPlugin(["list": ["conversations": [],
                                               "seats": [["name": "Engine", "agentId": "engine"], ["name": "Ustad", "agentId": "ustad"]]]])
        await model.inbox.refresh(target: "a", client: InboxClient(transport: plugin))
        let index = model.sidebarActivityIndex()
        // A seat with only workers has no second line at all.
        #expect(index["a|engine"] == nil)
        // A seat waiting on a question keeps that question and nothing else.
        #expect(index["a|ustad"] == SessionActivity(question: "allow merge?"))
        // Any other session keeps its running workers.
        #expect(index["a|zed"]?.workers == SessionChildren.Counts(working: 1, total: 1))

        // The same seats on another host than the inbox's are ordinary sessions.
        await model.inbox.refresh(target: "elsewhere", client: InboxClient(transport: plugin))
        #expect(model.sidebarActivityIndex()["a|engine"]?.workers == SessionChildren.Counts(working: 1, total: 1))
    }

    /// The composer keeps its pills only for a session the sidebar gives no row, and counts it from the same summaries.
    @Test @MainActor func composerPillsOnlyForSessionsWithoutARow() {
        let host = HostStore(offer: .direct(serverId: "a", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "测试", clientId: "test", appVersion: "test")
        host.agents["seat"] = Self.session("seat")
        host.agents["nested"] = Self.session("nested", ["labels": ["paseo.parent-agent-id": "seat"]])
        host.childSummaries["worker"] = Self.child("worker", of: "seat", .running, .running)
        host.childSummaries["grandchild"] = Self.child("grandchild", of: "worker", .error, .failed)
        let model = AppModel(testHosts: [host])
        model.hostFilter = nil
        #expect(model.sidebarListsSession("seat", on: host))
        #expect(!model.sidebarListsSession("nested", on: host))
        // A worker lives in a background workspace, outside the directory.
        #expect(!model.sidebarListsSession("worker", on: host))
        #expect(model.workerCounts(of: "worker", on: host) == SessionChildren.Counts(failed: 1, total: 1))
        #expect(model.workerCounts(of: "seat", on: host).runningAndWaiting == model.sidebarActivityIndex()["a|seat"]?.workers)
    }
}
