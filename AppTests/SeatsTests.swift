import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

@Suite struct SeatStateRecordTests {
    /// The readout exactly as the design's section 5 gives it.
    static let readout = """
    {
      "schema": "seat.state.v1",
      "generatedAt": "2026-12-03T21:40:00Z",
      "seats": [
        {
          "seat": "Engine",
          "agentId": "58e50f98-fd71-4476-8d57-055e0419e25c",
          "charter": "docs/plans/streams/engine-charter.md",
          "board": "docs/plans/streams/engine-status.md",
          "plans": [
            {
              "root": "StrengthArchitect-/docs/plans/engine-command-calls",
              "kind": "directory",
              "briefFile": "StrengthArchitect-/docs/plans/engine-command-calls/STATUS.md",
              "briefNote": "",
              "dispatches24h": 41,
              "lastDispatchAt": "2026-12-03T20:51:07Z",
              "lastCommit": { "sha": "55482332f7", "at": "2026-12-03T20:37:15Z", "ref": "origin/main" },
              "returnsSinceLastCommit": 3,
              "topRows72h": [
                { "plan": "docs/plans/engine-command-calls/step2-plans-runbook.md", "row": "D2", "dispatches": 33 }
              ]
            }
          ],
          "unboundDispatches24h": [
            { "plan": "docs/plans/smith-machine-exercises.md", "dispatches": 3 }
          ],
          "openRuns": [
            { "agentId": "…", "runDirectory": "runs/eng-cc-d2-readers-accessory-finish/cc-d2-readers-accessory-finish-04",
              "plan": "docs/plans/engine-command-calls/step2-plans-runbook.md", "row": "D2-readers-accessory-finish" }
          ],
          "headingWarnings": []
        }
      ]
    }
    """

    static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    @Test func decodesTheReadoutOfSectionFive() throws {
        let state = try #require(SeatState(try JSONValue.parse(Self.readout)))
        #expect(state.generatedAt == Self.date("2026-12-03T21:40:00Z"))
        #expect(state.seats.count == 1)
        let seat = try #require(state.seats.first)
        #expect(seat.seat == "Engine")
        #expect(seat.agentId == "58e50f98-fd71-4476-8d57-055e0419e25c")
        #expect(seat.charter == "docs/plans/streams/engine-charter.md")
        #expect(seat.board == "docs/plans/streams/engine-status.md")
        #expect(seat.headingWarnings.isEmpty)
        #expect(seat.unboundDispatches24h == [SeatPlanCount(plan: "docs/plans/smith-machine-exercises.md", dispatches: 3)])
        // Section 5's readout predates the run names: every new field reads as absent.
        #expect(seat.openRuns == [SeatRun(agentId: "…",
                                          runDirectory: "runs/eng-cc-d2-readers-accessory-finish/cc-d2-readers-accessory-finish-04",
                                          plan: "docs/plans/engine-command-calls/step2-plans-runbook.md",
                                          row: "D2-readers-accessory-finish")])
        #expect(seat.settledRuns24h.isEmpty)

        let plan = try #require(seat.plans.first)
        #expect(plan.root == "StrengthArchitect-/docs/plans/engine-command-calls")
        #expect(plan.kind == .directory)
        #expect(plan.briefFile == "StrengthArchitect-/docs/plans/engine-command-calls/STATUS.md")
        #expect(plan.briefNote == "")
        #expect(plan.dispatches24h == 41)
        #expect(plan.lastDispatchAt == Self.date("2026-12-03T20:51:07Z"))
        #expect(plan.lastCommit == SeatPlanCommit(sha: "55482332f7", at: Self.date("2026-12-03T20:37:15Z"), ref: "origin/main"))
        #expect(plan.returnsSinceLastCommit == 3)
        #expect(plan.topRows72h == [SeatRowCount(plan: "docs/plans/engine-command-calls/step2-plans-runbook.md", row: "D2", dispatches: 33)])
        #expect(plan.openPath == "StrengthArchitect-/docs/plans/engine-command-calls/STATUS.md")
    }

    @Test func opensTheBriefFileOrAFileRootAndNothingForABareDirectory() throws {
        let plans = try #require(SeatRecord(try JSONValue.parse("""
        { "seat": "Engine", "plans": [
            { "root": "StrengthArchitect-/docs/plans/engine-small-work.md", "kind": "file", "briefFile": null,
              "briefNote": "216368 bytes, not sent", "dispatches24h": 0, "lastDispatchAt": null, "lastCommit": null,
              "returnsSinceLastCommit": 0, "topRows72h": [] },
            { "root": "StrengthArchitect-/docs/plans/whole-athlete-request", "kind": "directory", "briefFile": null,
              "briefNote": "no STATUS.md", "dispatches24h": 2, "lastDispatchAt": "2026-12-02T09:00:00Z", "lastCommit": null,
              "returnsSinceLastCommit": 1, "topRows72h": [] } ] }
        """))).plans
        #expect(plans.map(\.kind) == [.file, .directory])
        #expect(plans.map(\.openPath) == ["StrengthArchitect-/docs/plans/engine-small-work.md", nil])
        #expect(plans.map(\.briefNote) == ["216368 bytes, not sent", "no STATUS.md"])
        #expect(plans.map(\.lastCommit) == [nil, nil])
        #expect(plans[0].lastDispatchAt == nil)
        #expect(SeatsPage.rootName(plans[0]) == "engine-small-work.md")
        #expect(SeatsPage.rootName(plans[1]) == "whole-athlete-request/")
    }

    @Test func refusesAnotherSchemaOrNoSeats() throws {
        #expect(SeatState(try JSONValue.parse(#"{"schema":"seat.state.v2","seats":[]}"#)) == nil)
        #expect(SeatState(try JSONValue.parse(#"{"seats":[]}"#)) == nil)
        #expect(SeatState(try JSONValue.parse(#"{"schema":"seat.state.v1"}"#)) == nil)
        let empty = try #require(SeatState(try JSONValue.parse(#"{"schema":"seat.state.v1","seats":[{"agentId":"x"}]}"#)))
        #expect(empty.seats.isEmpty)
    }

    @Test func callsSeatStateAndSeatHealthWithTheirInputs() async throws {
        let plugin = FakeInboxPlugin([
            "seat_state": try JSONValue.parse(Self.readout),
            "seat_health": try JSONValue.parse(#"{"started":true,"log":"/home/ryaan/.paseo/plugin-data/sa-inbox/seat-health/Engine-20261203T214000Z.log"}"#),
        ])
        let client = InboxClient(transport: plugin)
        _ = try await client.seatState()
        _ = try await client.seatState(seat: "Engine")
        let started = try await client.seatHealth(seat: "Engine")
        #expect(started == SeatHealthStart(log: "/home/ryaan/.paseo/plugin-data/sa-inbox/seat-health/Engine-20261203T214000Z.log"))
        #expect(await plugin.calls == [
            .init(method: "seat_state", input: [:]),
            .init(method: "seat_state", input: ["seat": "Engine"]),
            .init(method: "seat_health", input: ["seat": "Engine"]),
        ])
    }

    @Test func thePluginsErrorLineIsThrownInItsOwnWords() async throws {
        let plugin = FakeInboxPlugin([
            "seat_state": try JSONValue.parse(#"{"error":"build/worker: unknown command \"seat state\""}"#),
            "seat_health": try JSONValue.parse(#"{"error":"no seat Nobody"}"#),
        ])
        let client = InboxClient(transport: plugin)
        await #expect(throws: InboxError.plugin(#"build/worker: unknown command "seat state""#)) { try await client.seatState() }
        await #expect(throws: InboxError.plugin("no seat Nobody")) { try await client.seatHealth(seat: "Nobody") }
    }
}

@MainActor @Suite struct SeatsModelTests {
    static let inboxSeats = [InboxSeat(name: "Ustad", agentId: "ustad"), InboxSeat(name: "Engine", agentId: "engine-old"),
                             InboxSeat(name: "Decisions", agentId: "decisions")]

    @Test func withoutAReadoutThePageShowsTheInboxsSeatsAndTheError() async throws {
        let seats = SeatsModel()
        let plugin = FakeInboxPlugin(["seat_state": try JSONValue.parse(#"{"error":"seat state: no such command"}"#)])
        await seats.refresh(client: InboxClient(transport: plugin))
        #expect(seats.state == nil)
        #expect(seats.stateError == "seat state: no such command")
        let blocks = SeatsPage.blocks(state: seats.state, inboxSeats: Self.inboxSeats)
        #expect(blocks == [SeatBlock(name: "Ustad", agentId: "ustad", record: nil),
                           SeatBlock(name: "Engine", agentId: "engine-old", record: nil),
                           SeatBlock(name: "Decisions", agentId: "decisions", record: nil)])
    }

    @Test func aReadoutSetsTheSeatsAndTheirOrderAndALaterFailureKeepsIt() async throws {
        let seats = SeatsModel()
        let plugin = FakeInboxPlugin(["seat_state": try JSONValue.parse(SeatStateRecordTests.readout)])
        await seats.refresh(client: InboxClient(transport: plugin), now: Date(timeIntervalSince1970: 1000))
        #expect(seats.stateError == nil)
        let blocks = SeatsPage.blocks(state: seats.state, inboxSeats: Self.inboxSeats)
        // The record's seats only, in its order, with its agent id over the inbox's.
        #expect(blocks.map(\.name) == ["Engine"])
        #expect(blocks.map(\.agentId) == ["58e50f98-fd71-4476-8d57-055e0419e25c"])
        #expect(blocks.first?.record?.plans.count == 1)

        await plugin.setFailing(true)
        await seats.refresh(client: InboxClient(transport: plugin), now: Date(timeIntervalSince1970: 1060))
        #expect(seats.state?.seats.map(\.seat) == ["Engine"])
        #expect(seats.stateError != nil)
        #expect(seats.readAt == Date(timeIntervalSince1970: 1000))

        // No host with the plugin clears the page.
        await seats.refresh(client: nil)
        #expect(seats.state == nil)
        #expect(seats.stateError == nil)
    }

    @Test func pollsEveryMinuteInFrontAndEveryTwoMinutesOtherwise() async throws {
        let seats = SeatsModel()
        let start = Date(timeIntervalSince1970: 1000)
        #expect(seats.isDue(now: start, frontmost: false))
        #expect(seats.isDue(now: start, frontmost: true))
        let plugin = FakeInboxPlugin(["seat_state": try JSONValue.parse(SeatStateRecordTests.readout)])
        await seats.refresh(client: InboxClient(transport: plugin), now: start)
        #expect(!seats.isDue(now: start.addingTimeInterval(59), frontmost: true))
        #expect(seats.isDue(now: start.addingTimeInterval(60), frontmost: true))
        #expect(!seats.isDue(now: start.addingTimeInterval(119), frontmost: false))
        #expect(seats.isDue(now: start.addingTimeInterval(120), frontmost: false))
    }

    @Test func readsOnceForEachUnknownWorkerAtMostEveryFifteenSeconds() {
        let seats = SeatsModel()
        let start = Date(timeIntervalSince1970: 1000)
        #expect(!seats.readsForUnknownWorkers([], now: start))
        #expect(seats.readsForUnknownWorkers(["w1"], now: start))
        // The same worker is not read for again.
        #expect(!seats.readsForUnknownWorkers(["w1"], now: start.addingTimeInterval(60)))
        // A new one within 15 seconds waits, and is read for once they have passed.
        #expect(!seats.readsForUnknownWorkers(["w1", "w2"], now: start.addingTimeInterval(14)))
        #expect(seats.readsForUnknownWorkers(["w1", "w2"], now: start.addingTimeInterval(15)))
        #expect(!seats.readsForUnknownWorkers(["w2"], now: start.addingTimeInterval(40)))
    }

    @Test func theHealthReadShowsItsRunDirectoryOrItsError() async throws {
        let seats = SeatsModel()
        let log = "/home/ryaan/.paseo/plugin-data/sa-inbox/seat-health/Engine-1.log"
        let plugin = FakeInboxPlugin(["seat_health": ["started": true, "log": .string(log)]])
        await seats.readHealth(seat: "Engine", client: InboxClient(transport: plugin))
        #expect(seats.health["Engine"] == .started(SeatHealthStart(log: log)))
        // An answer naming a run directory, with or without the log, is still read.
        await seats.readHealth(seat: "Tooling", client: InboxClient(transport: FakeInboxPlugin([
            "seat_health": ["started": true, "runDirectory": "runs/seat-health/Tooling-1"]])))
        #expect(seats.health["Tooling"] == .started(SeatHealthStart(log: nil, runDirectory: "runs/seat-health/Tooling-1")))
        await seats.readHealth(seat: "Tooling", client: InboxClient(transport: FakeInboxPlugin([
            "seat_health": ["started": true, "log": .string(log), "runDirectory": "runs/seat-health/Tooling-2"]])))
        #expect(seats.health["Tooling"] == .started(SeatHealthStart(log: log, runDirectory: "runs/seat-health/Tooling-2")))
        await seats.readHealth(seat: "App", client: InboxClient(transport: FakeInboxPlugin(["seat_health": ["error": "busy"]])))
        #expect(seats.health["App"] == .failed("busy"))
        await seats.readHealth(seat: "Ustad", client: InboxClient(transport: FakeInboxPlugin(["seat_health": ["started": false]])))
        #expect(seats.health["Ustad"] == .failed("invalidResponse(\"seat_health\")"))
    }

    @Test func findsTheSeatsSessionByAgentIdOnThePluginsHostFirst() {
        let hosts: [(serverId: String, agents: [String: Agent])] = [
            ("mac", ["engine": InboxModelTests.session("engine", ["title": "Engine on mac"]),
                     "app": InboxModelTests.session("app")]),
            ("winbox", ["engine": InboxModelTests.session("engine", ["title": "Engine on winbox"]),
                        "ustad": InboxModelTests.session("ustad", ["archivedAt": "2026-12-03T10:00:00Z"])]),
        ]
        let engine = SeatsPage.session(agentId: "engine", hosts: hosts, preferred: "winbox")
        #expect(engine?.serverId == "winbox")
        #expect(engine?.agent.title == "Engine on winbox")
        #expect(SeatsPage.session(agentId: "app", hosts: hosts, preferred: "winbox")?.serverId == "mac")
        #expect(SeatsPage.session(agentId: "ustad", hosts: hosts, preferred: "winbox") == nil)
        #expect(SeatsPage.session(agentId: "gone", hosts: hosts, preferred: "winbox") == nil)
        #expect(SeatsPage.session(agentId: nil, hosts: hosts, preferred: "winbox") == nil)
    }


    @Test func countsTheSeatsOpenMailByState() {
        let mail = SeatsPage.mail(seat: "Engine", conversations: [
            InboxModelTests.conversation("w-5", "waiting_on_seat"),
            InboxModelTests.conversation("w-4", "waiting_on_you"),
            InboxModelTests.conversation("w-3", "closed"),
            InboxModelTests.conversation("w-2", "waiting_on_you", seat: "App"),
            InboxModelTests.conversation("w-1", "waiting_on_you"),
        ])
        #expect(mail.waitingOnYou.map(\.id) == ["w-4", "w-1"])
        #expect(mail.waitingOnSeat.map(\.id) == ["w-5"])
        #expect(mail.conversations.map(\.id) == ["w-4", "w-1", "w-5"])
        #expect(SeatsPage.mail(seat: "Ustad", conversations: []).isEmpty)
    }

    @Test func theStateLineReadsTheSession() throws {
        let start = SeatStateRecordTests.date("2026-12-03T21:00:00Z")
        let running = InboxModelTests.session("e", ["status": "running", "activeTurn": ["startedAt": "2026-12-03T21:00:00Z"],
                                                    "provider": "claude", "model": "claude-fable-5-2",
                                                    "lastUsage": ["contextWindowMaxTokens": 1_000_000, "contextWindowUsedTokens": 612_000]])
        #expect(SeatsPage.activity(of: running) == .running(turnStartedAt: start))
        #expect(SeatsPage.contextPercent(running) == 61)
        let permission: JSONValue = ["id": "p1", "kind": "tool", "title": "Run git push"]
        #expect(SeatsPage.activity(of: InboxModelTests.session("e", ["status": "running", "pendingPermissions": [permission]]))
                == .waitingOnPermission)
        #expect(SeatsPage.activity(of: InboxModelTests.session("e", ["status": "error"])) == .failed)
        #expect(SeatsPage.activity(of: InboxModelTests.session("e")) == .idle)
        #expect(SeatsPage.contextPercent(InboxModelTests.session("e")) == nil)

        #expect(SeatsPage.turnLength(since: start, now: start.addingTimeInterval(30)) == "<1m")
        #expect(SeatsPage.turnLength(since: start, now: start.addingTimeInterval(14 * 60 + 5)) == "14m")
        #expect(SeatsPage.turnLength(since: start, now: start.addingTimeInterval(65 * 60)) == "1h 05m")

        let providers: [JSONValue] = [["provider": "claude", "models": [["id": "claude-fable-5-2", "label": "Fable 5.2"]]]]
        #expect(SeatsPage.modelLabel(model: "claude-fable-5-2", provider: "claude", providers: providers) == "Fable 5.2")
        #expect(SeatsPage.modelLabel(model: "claude-opus-5-5", provider: "claude", providers: providers) == "claude-opus-5-5")
        #expect(SeatsPage.modelLabel(model: nil, provider: "claude", providers: providers) == nil)
    }
}

@MainActor @Suite struct WorkerNamingTests {
    /// Two seats; Engine's worker w1 is open, App's w1 settled (open wins), w2 settled under App.
    static let readout = """
    { "schema": "seat.state.v1", "generatedAt": "2026-12-03T22:00:00Z", "seats": [
      { "seat": "Engine", "agentId": "engine", "plans": [],
        "openRuns": [
          { "agentId": "w1", "runDirectory": "runs/eng-cc-d2/cc-d2-readers-accessory-finish-04",
            "plan": "docs/plans/engine-command-calls/step2-plans-runbook.md", "row": "D2",
            "name": "cc-d2-readers-accessory-finish-04", "outcome": "Finish the accessory readers in the C++ engine.",
            "job": "module", "startedAt": "2026-12-03T21:10:00Z" } ],
        "settledRuns24h": [] },
      { "seat": "App", "agentId": "app", "plans": [],
        "openRuns": [],
        "settledRuns24h": [
          { "agentId": "w1", "runDirectory": "runs/x/x-01", "plan": "docs/plans/other.md", "row": "X1", "name": "x-01",
            "outcome": "", "startedAt": "2026-12-03T08:00:00Z", "status": "done", "completedAt": "2026-12-03T09:00:00Z" },
          { "agentId": "w2", "runDirectory": "runs/app-logger/logger-02", "plan": "", "row": "",
            "outcome": "", "status": "failed", "completedAt": "2026-12-03T12:30:00Z" } ] } ] }
    """

    static func worker(_ id: String, title: String) -> Agent { InboxModelTests.session(id, ["title": .string(title)]) }

    @Test func decodesTheRunFieldsAndKeepsThemOptional() throws {
        let state = try #require(SeatState(try JSONValue.parse(Self.readout)))
        let open = try #require(state.seats.first?.openRuns.first)
        #expect(open.name == "cc-d2-readers-accessory-finish-04")
        #expect(open.outcome == "Finish the accessory readers in the C++ engine.")
        #expect(open.job == "module")
        #expect(open.startedAt == SeatStateRecordTests.date("2026-12-03T21:10:00Z"))
        #expect(open.status == nil)
        #expect(open.completedAt == nil)
        let settled = try #require(state.seats.last?.settledRuns24h)
        #expect(settled.map(\.status) == ["done", "failed"])
        #expect(settled.map(\.completedAt) == [SeatStateRecordTests.date("2026-12-03T09:00:00Z"),
                                               SeatStateRecordTests.date("2026-12-03T12:30:00Z")])
        // An empty outcome, a missing name, job and start read as absent.
        #expect(settled[1].name == nil)
        #expect(settled[1].outcome == nil)
        #expect(settled[1].job == nil)
        #expect(settled[1].startedAt == nil)
        // A run without an agent id cannot name anything and is dropped.
        let record = try #require(SeatRecord(try JSONValue.parse(#"{"seat":"Tooling","openRuns":[{"name":"a"}],"settledRuns24h":[{"agentId":""}]}"#)))
        #expect(record.openRuns.isEmpty)
        #expect(record.settledRuns24h.isEmpty)
    }

    @Test func buildsOneLookupFromEverySeatsOpenAndSettledRuns() throws {
        let runs = WorkerNaming.runs(SeatState(try JSONValue.parse(Self.readout)))
        #expect(Set(runs.keys) == ["w1", "w2"])
        #expect(runs["w1"]?.name == "cc-d2-readers-accessory-finish-04")
        #expect(runs["w2"]?.status == "failed")
        #expect(WorkerNaming.runs(nil).isEmpty)
    }

    @Test func choosesTheRunsNameOnlyForAWorkerTitleTheLookupKnows() throws {
        let runs = WorkerNaming.runs(SeatState(try JSONValue.parse(Self.readout)))
        let named = try #require(WorkerNaming.name(agentId: "w1", title: "sa-worker:53065e63", runs: runs))
        #expect(named == WorkerName(title: "cc-d2-readers-accessory-finish-04",
                                    detail: "step2-plans-runbook.md · D2 · Finish the accessory readers in the C++ engine.",
                                    tooltip: "Finish the accessory readers in the C++ engine."))
        #expect(WorkerNaming.name(agentId: "w1", title: "bl-worker:53065e63", runs: runs)?.title == "cc-d2-readers-accessory-finish-04")
        // A run with no name, plan or outcome is named by its run directory and has no second line.
        #expect(WorkerNaming.name(agentId: "w2", title: "sa-worker:aa", runs: runs) == WorkerName(title: "logger-02", detail: nil, tooltip: nil))
        // Any other title, or a worker the lookup lacks, keeps its title.
        #expect(WorkerNaming.name(agentId: "w1", title: "Engine", runs: runs) == nil)
        #expect(WorkerNaming.name(agentId: "w1", title: nil, runs: runs) == nil)
        #expect(WorkerNaming.name(agentId: "w9", title: "sa-worker:ff", runs: runs) == nil)
        #expect(WorkerNaming.title(of: Self.worker("w1", title: "sa-worker:53065e63"), runs: runs) == "cc-d2-readers-accessory-finish-04")
        #expect(WorkerNaming.title(of: Self.worker("w9", title: "sa-worker:ff"), runs: runs) == "sa-worker:ff")
        #expect(WorkerNaming.title(of: Self.worker("w1", title: "Engine"), runs: runs) == "Engine")
    }

    @Test func findsWorkerSessionsTheLookupLacks() throws {
        let runs = WorkerNaming.runs(SeatState(try JSONValue.parse(Self.readout)))
        let unknown = WorkerNaming.unknownWorkers([
            Self.worker("w1", title: "sa-worker:1"),
            Self.worker("w8", title: "sa-worker:8"),
            Self.worker("w9", title: "bl-worker:9"),
            Self.worker("s1", title: "Engine"),
            InboxModelTests.session("w7", ["title": "sa-worker:7", "archivedAt": "2026-12-03T10:00:00Z"]),
        ], runs: runs)
        #expect(unknown == ["w8", "w9"])
    }

    @Test func aReadSetsTheLookupAndNoHostClearsIt() async throws {
        let seats = SeatsModel()
        await seats.refresh(client: InboxClient(transport: FakeInboxPlugin(["seat_state": try JSONValue.parse(Self.readout)])))
        #expect(Set(seats.workerRuns.keys) == ["w1", "w2"])
        await seats.refresh(client: nil)
        #expect(seats.workerRuns.isEmpty)
    }

    @Test func pendingPromptsNameTheirWorker() throws {
        let runs = WorkerNaming.runs(SeatState(try JSONValue.parse(Self.readout)))
        let permission: JSONValue = ["id": "p1", "kind": "tool", "title": "Run git push"]
        let rows = InboxGroups.prompts(in: [("winbox", "winbox", [
            InboxModelTests.session("w1", ["title": "sa-worker:1", "pendingPermissions": [permission]]),
            InboxModelTests.session("w9", ["title": "sa-worker:9", "pendingPermissions": [permission]]),
        ])], workerRuns: runs)
        #expect(rows.map(\.sessionTitle) == ["cc-d2-readers-accessory-finish-04", "sa-worker:9"])
        #expect(rows.map(\.tooltip) == ["Finish the accessory readers in the C++ engine.", nil])
    }
}
