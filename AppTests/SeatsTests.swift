import Foundation
import Observation
import Testing
#if os(macOS)
import AppKit
import SwiftUI
#endif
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
        // Section 5's readout predates the run names: every new field reads as absent.
        #expect(seat.openRuns == [SeatRun(agentId: "…",
                                          runDirectory: "runs/eng-cc-d2-readers-accessory-finish/cc-d2-readers-accessory-finish-04",
                                          plan: "docs/plans/engine-command-calls/step2-plans-runbook.md",
                                          row: "D2-readers-accessory-finish")])
        #expect(seat.settledRuns24h.isEmpty)
        // It also predates `staleRows`: absent, not empty.
        #expect(seat.plans == [SeatPlan(root: "StrengthArchitect-/docs/plans/engine-command-calls", kind: .directory, staleRows: nil)])
    }

    @Test func decodesAnOptionalCoordinator() throws {
        let state = try #require(SeatState(try JSONValue.parse("""
        {"schema":"seat.state.v1","seats":[
          {"seat":"Build","agentId":"build","coordinator":{"agentId":"dispatch"}},
          {"seat":"Review","agentId":"review"},
          {"seat":"Release","agentId":"release","coordinator":{"agentId":17}}
        ]}
        """)))
        #expect(state.seats.map(\.agentId) == ["build", "review", "release"])
        #expect(state.seats.map(\.coordinatorAgentId) == ["dispatch", nil, nil])
    }

    @Test func decodesTheResultsNotYetInThePlanAndIgnoresTheUnreadList() throws {
        let plans = try #require(SeatRecord(try JSONValue.parse("""
        { "seat": "Tooling", "plans": [
            { "root": "docs/plans/tooling-decision-inbox.md", "kind": "file",
              "staleRows": [
                { "runDirectory": "runs/tooling-paseo-native/seats-02", "plan": "docs/plans/tooling-decision-inbox.md",
                  "row": "I8", "returnedAt": "2026-12-04T08:12:00Z" },
                { "runDirectory": "runs/x/y", "plan": "docs/plans/tooling-decision-inbox.md", "row": "I9", "returnedAt": null } ],
              "staleRowsUnread": ["docs/plans/other.md"] },
            { "root": "docs/plans/streams", "kind": "directory", "staleRows": [], "staleRowsUnread": [] } ] }
        """))).plans
        #expect(plans.map(\.kind) == [.file, .directory])
        #expect(plans[0].staleRows == [
            SeatStaleRow(runDirectory: "runs/tooling-paseo-native/seats-02", plan: "docs/plans/tooling-decision-inbox.md",
                         row: "I8", returnedAt: Self.date("2026-12-04T08:12:00Z")),
            SeatStaleRow(runDirectory: "runs/x/y", plan: "docs/plans/tooling-decision-inbox.md", row: "I9", returnedAt: nil),
        ])
        #expect(plans[1].staleRows == [])
        #expect(SeatsPage.rootName(plans[0]) == "tooling-decision-inbox.md")
        #expect(SeatsPage.rootName(plans[1]) == "streams/")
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
        let blocks = SeatsPage.seats(state: seats.state, inboxSeats: Self.inboxSeats)
        #expect(blocks == [SeatsPage.Seat(name: "Ustad", agentId: "ustad", coordinatorAgentId: nil, record: nil),
                           SeatsPage.Seat(name: "Engine", agentId: "engine-old", coordinatorAgentId: nil, record: nil),
                           SeatsPage.Seat(name: "Decisions", agentId: "decisions", coordinatorAgentId: nil, record: nil)])
    }

    @Test func aReadoutSetsTheSeatsAndTheirOrderAndALaterFailureKeepsIt() async throws {
        let seats = SeatsModel()
        let plugin = FakeInboxPlugin(["seat_state": try JSONValue.parse(SeatStateRecordTests.readout)])
        await seats.refresh(client: InboxClient(transport: plugin), now: Date(timeIntervalSince1970: 1000))
        #expect(seats.stateError == nil)
        let blocks = SeatsPage.seats(state: seats.state, inboxSeats: Self.inboxSeats)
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

    @Test func aClearedReadCannotPublishAndTheNextReadCan() async throws {
        let seats = SeatsModel()
        let old = try JSONValue.parse(WorkerNamingTests.readout)
        let fresh = try JSONValue.parse(SeatStateRecordTests.readout)
        let plugin = FakeInboxPlugin(["seat_state": old])
        let client = InboxClient(transport: plugin)
        let start = Date(timeIntervalSince1970: 1000)
        await seats.refresh(client: client, now: start)
        #expect(!seats.workerRuns.isEmpty)

        let pending = PendingSeatRead()
        let read = Task {
            await seats.refresh(client: InboxClient(transport: pending), now: start.addingTimeInterval(1))
        }
        var started = pending.started.stream.makeAsyncIterator()
        _ = await started.next()
        #expect(seats.reading)

        // A host loss clears the published value but the pending read still owns the in-flight slot.
        await seats.refresh(client: nil)
        #expect(seats.state == nil)
        #expect(seats.planProgress.isEmpty)
        #expect(seats.workerRuns.isEmpty)
        #expect(seats.readAt == nil)
        #expect(seats.reading)
        await seats.refresh(client: client)
        #expect(await plugin.calls.count == 1)

        pending.reply.continuation.yield(old)
        pending.reply.continuation.finish()
        await read.value
        #expect(!seats.reading)
        #expect(seats.state == nil)
        #expect(seats.workerRuns.isEmpty)
        #expect(seats.readAt == nil)
        #expect(seats.stateError == nil)

        let now = start.addingTimeInterval(2)
        await plugin.set("seat_state", fresh)
        await seats.refresh(client: client, now: now)
        #expect(await plugin.calls.count == 2)
        #expect(seats.state == SeatState(fresh))
        #expect(seats.readAt == now)
    }

    private struct PendingSeatRead: InboxTransport {
        let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let reply = AsyncStream<JSONValue>.makeStream(bufferingPolicy: .bufferingNewest(1))

        func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue {
            started.continuation.yield(())
            started.continuation.finish()
            var replies = reply.stream.makeAsyncIterator()
            return await replies.next() ?? .null
        }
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

    /// The loop sleeps until this time: the earliest of the next read, the next read for an unknown worker and a
    /// check's bound. With no host only the bound is left.
    @Test func theNextDueTimeIsTheEarliestWorkLeft() async throws {
        let seats = SeatsModel()
        let start = Date(timeIntervalSince1970: 1000)
        #expect(seats.nextDue(frontmost: false, reachable: false) == nil)
        #expect(seats.nextDue(frontmost: false, reachable: true) == .distantPast)
        let plugin = FakeInboxPlugin(["seat_state": try JSONValue.parse(SeatStateRecordTests.readout), "seat_health": ["started": true]])
        await seats.refresh(client: InboxClient(transport: plugin), now: start)
        #expect(seats.nextDue(frontmost: true, reachable: true) == start.addingTimeInterval(60))
        #expect(seats.nextDue(frontmost: false, reachable: true) == start.addingTimeInterval(120))

        // A worker the lookup lacks: due at once the first time, then 15 seconds after the last such read.
        seats.noteUnknownWorker("w8")
        #expect(seats.nextDue(frontmost: false, reachable: true) == .distantPast)
        #expect(seats.readsForUnknownWorkers(now: start.addingTimeInterval(5)))
        seats.noteUnknownWorker("w9")
        #expect(seats.nextDue(frontmost: false, reachable: true) == start.addingTimeInterval(20))
        _ = seats.readsForUnknownWorkers(now: start.addingTimeInterval(20))

        // A check due to end before the next read wakes the loop at its bound, with or without a host.
        let checkStart = start.addingTimeInterval(30)
        await seats.startCheck(seat: "Engine", client: InboxClient(transport: plugin), now: checkStart)
        let bound = checkStart.addingTimeInterval(SeatsModel.checkBound)
        #expect(seats.nextDue(frontmost: false, reachable: false) == bound)
        #expect(seats.nextDue(frontmost: false, reachable: true) == start.addingTimeInterval(120))
        seats.expireChecks(now: bound)
        #expect(seats.nextDue(frontmost: false, reachable: false) == nil)
    }

    @Test func readsOnceForEachUnknownWorkerAtMostEveryFifteenSeconds() {
        let seats = SeatsModel()
        let start = Date(timeIntervalSince1970: 1000)
        #expect(!seats.readsForUnknownWorkers(now: start))
        seats.noteUnknownWorker("w1")
        #expect(seats.readsForUnknownWorkers(now: start))
        #expect(seats.unknownWorkers.isEmpty)
        // The same worker is not noted or read for again.
        seats.noteUnknownWorker("w1")
        #expect(!seats.readsForUnknownWorkers(now: start.addingTimeInterval(60)))
        // A new one within 15 seconds waits, and is read for once they have passed.
        seats.noteUnknownWorker("w2")
        #expect(!seats.readsForUnknownWorkers(now: start.addingTimeInterval(14)))
        #expect(seats.readsForUnknownWorkers(now: start.addingTimeInterval(15)))
        #expect(!seats.readsForUnknownWorkers(now: start.addingTimeInterval(40)))
    }

    @Test func aReadoutThatNamesANotedWorkerDropsIt() async throws {
        let seats = SeatsModel()
        seats.noteUnknownWorker("w1")
        seats.noteUnknownWorker("w8")
        await seats.refresh(client: InboxClient(transport: FakeInboxPlugin(["seat_state": try JSONValue.parse(WorkerNamingTests.readout)])))
        #expect(seats.unknownWorkers == ["w8"])
        // A worker the readout names is never noted.
        seats.noteUnknownWorker("w2")
        #expect(seats.unknownWorkers == ["w8"])
    }

    /// The button reads "Run plan check now", asks once, then is disabled with "running since" until the bound
    /// passes. A failure to start enables it again with the plugin's answer; a second start while one runs makes
    /// no call.
    @Test func thePlanCheckButtonAsksThenRunsUntilItsBound() async throws {
        let seats = SeatsModel()
        let start = Date(timeIntervalSince1970: 1_000_000)
        func button(_ seat: String, now: Date = start) -> SeatCheckButton {
            SeatsPage.checkButton(seats.checks[seat], confirming: seats.confirmingCheck == seat, now: now)
        }
        #expect(button("Engine") == .ready)

        seats.askToCheck("Engine")
        #expect(button("Engine") == .confirming)
        #expect(button("App") == .ready)
        seats.cancelCheck()
        #expect(button("Engine") == .ready)

        let plugin = FakeInboxPlugin(["seat_health": ["started": true, "log": "/tmp/Engine.log"]])
        seats.askToCheck("Engine")
        await seats.startCheck(seat: "Engine", client: InboxClient(transport: plugin), now: start)
        #expect(seats.confirmingCheck == nil)
        #expect(button("Engine") == .running(since: SeatsPage.clock(start, now: start)))
        // Clicking again neither asks nor starts a second check.
        seats.askToCheck("Engine")
        #expect(seats.confirmingCheck == nil)
        await seats.startCheck(seat: "Engine", client: InboxClient(transport: plugin), now: start.addingTimeInterval(5))
        #expect(await plugin.calls == [.init(method: "seat_health", input: ["seat": "Engine"])])

        // It stays running until the bound passes, then the button is ready again.
        seats.expireChecks(now: start.addingTimeInterval(SeatsModel.checkBound - 1))
        #expect(seats.isChecking("Engine"))
        seats.expireChecks(now: start.addingTimeInterval(SeatsModel.checkBound))
        #expect(!seats.isChecking("Engine"))
        #expect(button("Engine") == .ready)

        // A check that does not start shows why and leaves the button ready.
        await seats.startCheck(seat: "App", client: InboxClient(transport: FakeInboxPlugin(["seat_health": ["error": "busy"]])), now: start)
        #expect(seats.checks["App"] == .failed("busy"))
        #expect(button("App") == .ready)
    }

    /// Two checks started at different times each end at their own bound.
    @Test func eachCheckEndsAtItsOwnBound() async {
        let seats = SeatsModel()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let client = InboxClient(transport: FakeInboxPlugin(["seat_health": ["started": true]]))
        await seats.startCheck(seat: "Engine", client: client, now: start)
        await seats.startCheck(seat: "App", client: client, now: start.addingTimeInterval(300))
        seats.expireChecks(now: start.addingTimeInterval(SeatsModel.checkBound))
        #expect(!seats.isChecking("Engine"))
        #expect(seats.isChecking("App"))
        seats.expireChecks(now: start.addingTimeInterval(SeatsModel.checkBound + 300))
        #expect(!seats.isChecking("App"))
        #expect(seats.checks.isEmpty)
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
        let running = InboxModelTests.session("e", ["status": "running", "activeTurn": ["startedAt": "2026-12-03T21:00:00Z"]])
        #expect(SeatsPage.activity(of: running) == .running(turnStartedAt: start))
        let permission: JSONValue = ["id": "p1", "kind": "tool", "title": "Run git push"]
        #expect(SeatsPage.activity(of: InboxModelTests.session("e", ["status": "running", "pendingPermissions": [permission]]))
                == .waitingOnPermission)
        #expect(SeatsPage.activity(of: InboxModelTests.session("e", ["status": "error"])) == .failed)
        #expect(SeatsPage.activity(of: InboxModelTests.session("e", ["updatedAt": "2026-12-03T21:00:00Z"])) == .idle(since: start))
        #expect(SeatsPage.activity(of: InboxModelTests.session("e")) == .idle(since: nil))

        let now = start.addingTimeInterval(600)
        let time = SeatsPage.clock(start, now: now)
        #expect(SeatsPage.statusText(.running(turnStartedAt: start), now: now)
                == String(localized: "mid-turn since \(time)", bundle: AppBuild.resources))
        #expect(SeatsPage.statusText(.idle(since: start), now: now)
                == String(localized: "idle since \(time)", bundle: AppBuild.resources))
        // Another day carries the date.
        #expect(SeatsPage.clock(start, now: start.addingTimeInterval(2 * 86_400)) != time)
        #expect(SeatsPage.workersText(0) == nil)
        #expect(SeatsPage.workersText(1) != nil)
    }
}

/// The page's blocks, derived from the readout, the sessions, the inbox and the checks.
@MainActor @Suite struct SeatCardTests {
    static let now = SeatStateRecordTests.date("2026-12-04T10:00:00Z")

    /// Two seats: Engine with a product plan folder carrying two results not yet in it and a file plan with none,
    /// Tooling with a workspace plan file from a readout that predates `staleRows`.
    static let readout = """
    { "schema": "seat.state.v1", "seats": [
        { "seat": "Engine", "agentId": "engine", "plans": [
            { "root": "StrengthArchitect-/docs/plans/engine-command-calls", "kind": "directory",
              "staleRows": [
                { "runDirectory": "runs/eng/d2-04", "plan": "x.md", "row": "D2", "returnedAt": "2026-12-04T09:12:00Z" },
                { "runDirectory": "runs/eng/d3-01", "plan": "x.md", "row": "", "returnedAt": null } ] },
            { "root": "StrengthArchitect-/docs/plans/engine-small-work.md", "kind": "file", "staleRows": [] } ] },
        { "seat": "Tooling", "agentId": "tooling", "plans": [
            { "root": "docs/plans/tooling-decision-inbox.md", "kind": "file" } ] } ] }
    """

    static func page(state: SeatState?, sessions: [String: Agent] = [:], running: [String: Int] = [:],
                     conversations: [InboxConversation] = [], checks: [String: SeatCheck] = [:],
                     confirming: String? = nil) -> SeatsPageContent {
        SeatsPage.content(state: state, progress: SeatsPage.progress(state), stateError: nil, readAt: nil, inboxSeats: [],
                          conversations: conversations,
                          checks: checks, confirming: confirming,
                          session: { id in id.flatMap { sessions[$0] }.map { (serverId: "host", agent: $0) } },
                          runningWorkers: { running[$0.agentId] ?? 0 }, now: now)
    }

    @Test func aSplitSeatShowsBothSessionsAndCountsTheirWorkers() async throws {
        let host = InboxConversationTests.host()
        host.agents["build"] = InboxModelTests.session("build", [
            "model": "decision-model", "status": "running",
            "lastUsage": ["contextWindowUsedTokens": 30_000, "contextWindowMaxTokens": 100_000],
        ])
        host.agents["dispatch"] = InboxModelTests.session("dispatch", [
            "model": "dispatch-model", "status": "error", "requiresAttention": true, "attentionReason": "error",
            "lastUsage": ["contextWindowUsedTokens": 80_000, "contextWindowMaxTokens": 100_000],
        ])
        for (id, parent) in [("worker-1", "build"), ("worker-2", "dispatch"), ("worker-3", "dispatch"),
                             ("unrelated", "other")] {
            host.childSummaries[id] = ChildSessionSummary(id: id, parentAgentId: parent, status: .running, bucket: .running)
        }
        let model = AppModel(testHosts: [host])
        let plugin = FakeInboxPlugin(["seat_state": try JSONValue.parse("""
        {"schema":"seat.state.v1","seats":[{"seat":"Build","agentId":"build","coordinator":{"agentId":"dispatch"}}]}
        """)])
        await model.seats.refresh(client: InboxClient(transport: plugin))

        let page = model.makeSeatsPage(now: Self.now)
        #expect(page.cards.map(\.name) == ["Build"])
        let card = try #require(page.cards.first)
        let coordinator = try #require(card.coordinatorSession)
        let decider = AgentRef(serverId: host.id, agentId: "build")
        let dispatcher = AgentRef(serverId: host.id, agentId: "dispatch")
        let deciderContext = 0.3.formatted(.percent.precision(.fractionLength(0)))
        let coordinatorContext = 0.8.formatted(.percent.precision(.fractionLength(0)))
        #expect(card.primarySession == SeatSessionLine(
            title: String(localized: "Decider", bundle: AppBuild.resources),
            session: decider, bucket: .running, status: SeatsPage.statusText(.running(turnStartedAt: nil), now: Self.now),
            model: "decision-model", context: String(localized: "Context \(deciderContext)", bundle: AppBuild.resources)))
        #expect(coordinator == SeatSessionLine(
            title: String(localized: "Coordinator", bundle: AppBuild.resources),
            session: dispatcher, bucket: .failed, status: SeatsPage.statusText(.failed, now: Self.now),
            model: "dispatch-model", context: String(localized: "Context \(coordinatorContext)", bundle: AppBuild.resources)))
        #expect(card.runningWorkers == 3)
        #expect(card.workers == SeatsPage.workersText(3))
        #expect(card.workerParents == [SeatWorkerParents(serverId: host.id, agentIds: ["build", "dispatch"])])

        model.openSeatSession(card.primarySession.session)
        #expect(model.destination == .agent(decider))
        model.openSeatSession(coordinator.session)
        #expect(model.destination == .agent(dispatcher))
    }

    @Test func theInboxFillsInCoordinatorsWhileTheReadoutCatchesUp() throws {
        let inboxSeats = [InboxSeat(name: "Build", agentId: "build", coordinatorAgentId: "dispatch"),
                          InboxSeat(name: "Review", agentId: "review", coordinatorAgentId: "review-dispatch")]
        let stale = try #require(SeatState(try JSONValue.parse("""
        {"schema":"seat.state.v1","seats":[{"seat":"Build","agentId":"build","coordinator":{"agentId":"old-dispatch"}}]}
        """)))
        let sessions = ["dispatch": InboxModelTests.session("dispatch"),
                        "review-dispatch": InboxModelTests.session("review-dispatch")]
        for state in [nil, stale] as [SeatState?] {
            let page = SeatsPage.content(state: state, progress: [:], stateError: nil, readAt: nil, inboxSeats: inboxSeats,
                                         conversations: [], checks: [:], confirming: nil,
                                         session: { id in id.flatMap { sessions[$0] }.map { ("host", $0) } },
                                         runningWorkers: { _ in 0 }, now: Self.now)
            #expect(page.cards.map(\.name) == ["Build", "Review"])
            #expect(page.cards.map { $0.coordinatorSession?.session?.agentId } == ["dispatch", "review-dispatch"])
        }
    }

    @Test func aBlockShowsTheSeatItsConversationsAndItsPlans() throws {
        let state = try #require(SeatState(try JSONValue.parse(Self.readout)))
        let engine = InboxModelTests.session("engine", ["status": "running", "activeTurn": ["startedAt": "2026-12-04T09:42:00Z"]])
        let page = Self.page(state: state, sessions: ["engine": engine], running: ["engine": 2], conversations: [
            InboxModelTests.conversation("w-5", "waiting_on_seat"),
            InboxModelTests.conversation("w-4", "waiting_on_you"),
            InboxModelTests.conversation("w-3", "closed"),
            InboxModelTests.conversation("w-2", "waiting_on_you", seat: "Tooling"),
        ])
        #expect(page.cards.map(\.name) == ["Engine", "Tooling"])

        let card = page.cards[0]
        #expect(card.primarySession.session == AgentRef(serverId: "host", agentId: "engine"))
        #expect(card.primarySession.status == SeatsPage.statusText(.running(turnStartedAt: SeatStateRecordTests.date("2026-12-04T09:42:00Z")), now: Self.now))
        #expect(card.primarySession.title == card.name)
        #expect(card.primarySession.model == nil)
        #expect(card.primarySession.context == nil)
        #expect(card.coordinatorSession == nil)
        #expect(card.workerParents == [SeatWorkerParents(serverId: "host", agentIds: ["engine"])])
        #expect(card.runningWorkers == 2)
        #expect(card.workers == SeatsPage.workersText(2))
        // Waiting on him first; closed ones left out; another seat's not here.
        #expect(card.conversations.map(\.id) == ["w-4", "w-5"])
        #expect(card.conversations.map(\.waitingOnYou) == [true, false])
        #expect(card.check == .ready)
        #expect(card.checkError == nil)

        // A folder offers its STATUS.md and README.md; a file opens itself.
        let folder = card.plans[0]
        #expect(folder.name == "engine-command-calls/")
        #expect(folder.namePath == nil)
        #expect(folder.links.map(\.path) == ["StrengthArchitect-/docs/plans/engine-command-calls/STATUS.md",
                                             "StrengthArchitect-/docs/plans/engine-command-calls/README.md"])
        #expect(folder.staleHeading == String(localized: "Results not yet in the published plan", bundle: AppBuild.resources))
        #expect(folder.stale.map(\.row) == ["D2", "—"])
        #expect(folder.stale[0].returned == String(localized: "returned \(SeatsPage.clock(SeatStateRecordTests.date("2026-12-04T09:12:00Z"), now: Self.now))", bundle: AppBuild.resources))
        #expect(folder.stale[1].returned == "")
        let file = card.plans[1]
        #expect(file.namePath == "StrengthArchitect-/docs/plans/engine-small-work.md")
        #expect(file.links.isEmpty)
        // An empty list shows nothing extra.
        #expect(file.stale.isEmpty)

        // Tooling has no session on a connected host, and its readout has no `staleRows`.
        let tooling = page.cards[1]
        #expect(tooling.primarySession.session == nil)
        #expect(tooling.primarySession.bucket == nil)
        #expect(tooling.primarySession.status == String(localized: "no session", bundle: AppBuild.resources))
        #expect(tooling.workers == nil)
        #expect(tooling.conversations.map(\.id) == ["w-2"])
        #expect(tooling.plans.map(\.stale) == [[]])
        #expect(tooling.plans[0].staleHeading == String(localized: "Results not yet written into the plan", bundle: AppBuild.resources))
        // This readout predates `progress`: no plan shows any.
        #expect(page.cards.flatMap(\.plans).allSatisfy { $0.progress == nil })
    }

    @Test func theCheckAndItsFailureShowOnTheirSeat() throws {
        let state = try #require(SeatState(try JSONValue.parse(Self.readout)))
        let since = Self.now.addingTimeInterval(-120)
        let page = Self.page(state: state, checks: ["Engine": .running(since: since), "Tooling": .failed("no seat Tooling")])
        #expect(page.cards[0].check == .running(since: SeatsPage.clock(since, now: Self.now)))
        #expect(page.cards[0].checkError == nil)
        #expect(page.cards[1].check == .ready)
        #expect(page.cards[1].checkError == "no seat Tooling")
        #expect(Self.page(state: state, confirming: "Tooling").cards.map(\.check) == [.ready, .confirming])
    }

    /// The page follows the readout, the seat's session, its workers and the checks while it is shown, and stops
    /// when its task is cancelled.
    @Test func thePageFollowsItsInputsWhileShown() async throws {
        let host = InboxConversationTests.host()
        host.agents["engine"] = InboxModelTests.session("engine", ["status": "running"])
        let model = AppModel(testHosts: [host])
        let plugin = FakeInboxPlugin(["list": InboxModelTests.listJSON([("w-1", "waiting_on_you")]),
                                      "seat_state": try JSONValue.parse(Self.readout),
                                      "seat_health": ["started": true]])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        let following = Task { await model.followSeatsPage() }
        defer { following.cancel() }

        // Before a readout: the inbox's seat, its session and its conversation.
        #expect(await InboxConversationTests.until { model.seatsPage.cards.map(\.name) == ["Engine"] })
        #expect(model.seatsPage.cards[0].conversations.map(\.id) == ["w-1"])
        #expect(model.seatsPage.cards[0].plans.isEmpty)

        // The readout brings its plans and Tooling.
        await model.seats.refresh(client: InboxClient(transport: plugin))
        #expect(await InboxConversationTests.until { model.seatsPage.cards.map(\.name) == ["Engine", "Tooling"] })
        #expect(model.seatsPage.cards[0].plans.count == 2)
        #expect(model.seatsPage.readAt != nil)

        // A worker starts, the turn ends, a check starts.
        host.childSummaries["w"] = ChildSessionSummary(id: "w", parentAgentId: "engine", parentServerId: nil, status: .running, bucket: .running)
        #expect(await InboxConversationTests.until { model.seatsPage.cards[0].runningWorkers == 1 })
        host.agents["engine"] = InboxModelTests.session("engine")
        #expect(await InboxConversationTests.until { model.seatsPage.cards[0].primarySession.status == String(localized: "idle", bundle: AppBuild.resources) })
        model.seats.askToCheck("Engine")
        #expect(await InboxConversationTests.until { model.seatsPage.cards[0].check == .confirming })
        await model.seats.startCheck(seat: "Engine", client: InboxClient(transport: plugin))
        #expect(await InboxConversationTests.until { if case .running = model.seatsPage.cards[0].check { true } else { false } })

        // Once the page goes, the blocks stop following.
        following.cancel()
        try? await Task.sleep(for: .milliseconds(50))
        host.childSummaries["w"] = nil
        try? await Task.sleep(for: .milliseconds(200))
        #expect(model.seatsPage.cards[0].runningWorkers == 1)
    }
}

/// Each bound plan's progress: decoded from the readout, derived once per readout into the page's lines.
@MainActor @Suite struct SeatProgressTests {
    /// Engine's readout of 4 December 14:20, trimmed to its progress: the command-calls folder of eight files (no
    /// `progressTotal` yet), one of them with 14 parents, and a file plan with rows landed but not marked.
    static let engineReadout = """
    { "schema": "seat.state.v1", "seats": [
      { "seat": "Engine", "agentId": "engine", "plans": [
        { "root": "StrengthArchitect-/docs/plans/engine-command-calls", "kind": "directory", "staleRows": [],
          "progress": [
            {"file":"docs/plans/engine-command-calls/STATUS.md","onMain":0,"atGate":0,"running":36,"notStarted":33,"rows":[],"onMainUnmarked":[]},
            {"file":"docs/plans/engine-command-calls/designs/build-result-whole.md","onMain":0,"atGate":0,"running":0,"notStarted":3,"rows":[],"onMainUnmarked":[]},
            {"file":"docs/plans/engine-command-calls/designs/catalogue-admission.md","onMain":0,"atGate":0,"running":0,"notStarted":7,"rows":[],"onMainUnmarked":[]},
            {"file":"docs/plans/engine-command-calls/lifetimes-runbook.md","onMain":46,"atGate":0,"running":2,"notStarted":1,"rows":[],"onMainUnmarked":[]},
            {"file":"docs/plans/engine-command-calls/step2-plans-runbook.md","onMain":90,"atGate":1,"running":10,"notStarted":4,
             "rows":[{"row":"D2","pieces":{"onMain":0,"atGate":1,"running":6,"notStarted":1}},{"row":"D2.F","pieces":{"onMain":0,"atGate":0,"running":3,"notStarted":0}}],
             "onMainUnmarked":["D2-readers-selected-positions","D2-readers-accepted-rows","D2-readers-accessory-operands","D2-readers-session-regulation","D2-readers-finish-source","D2-readers-full-finish","D2-readers-scheme-source","D2-readers-identity-interning","D2-readers-revision-source"]},
            {"file":"docs/plans/engine-command-calls/step3-staging-runbook.md","onMain":16,"atGate":0,"running":0,"notStarted":0,"rows":[],"onMainUnmarked":[]},
            {"file":"docs/plans/engine-command-calls/step4-build-interior-runbook.md","onMain":72,"atGate":0,"running":4,"notStarted":0,"rows":[],"onMainUnmarked":["I9"]},
            {"file":"docs/plans/engine-command-calls/step5-reply-runbook.md","onMain":108,"atGate":3,"running":8,"notStarted":50,
             "rows":[{"row":"E10-sink","pieces":{"onMain":21,"atGate":2,"running":0,"notStarted":7}},{"row":"E10-build-admission","pieces":{"onMain":2,"atGate":0,"running":0,"notStarted":1}},
                     {"row":"E10-accessory-choice","pieces":{"onMain":2,"atGate":0,"running":0,"notStarted":1}},{"row":"E10-athlete-facts","pieces":{"onMain":8,"atGate":0,"running":0,"notStarted":1}},
                     {"row":"E10-build-output","pieces":{"onMain":10,"atGate":1,"running":3,"notStarted":5}},{"row":"E10-calendar","pieces":{"onMain":6,"atGate":0,"running":0,"notStarted":3}},
                     {"row":"E10-member-writer","pieces":{"onMain":3,"atGate":0,"running":0,"notStarted":1}},{"row":"E10-catalogue","pieces":{"onMain":4,"atGate":0,"running":0,"notStarted":0}},
                     {"row":"E10-off-plan","pieces":{"onMain":1,"atGate":0,"running":0,"notStarted":1}},{"row":"E10-revision-assembly","pieces":{"onMain":1,"atGate":0,"running":0,"notStarted":1}},
                     {"row":"E10-review-restores","pieces":{"onMain":5,"atGate":0,"running":0,"notStarted":0}},{"row":"E10-revision-edits","pieces":{"onMain":3,"atGate":0,"running":0,"notStarted":2}},
                     {"row":"E10-safety","pieces":{"onMain":0,"atGate":0,"running":0,"notStarted":2}},{"row":"E10-work-safety","pieces":{"onMain":1,"atGate":0,"running":0,"notStarted":1}}],
             "onMainUnmarked":["E10","E10-membership"]} ] },
        { "root": "StrengthArchitect-/docs/plans/engine-small-work.md", "kind": "file", "staleRows": [],
          "progress": [ {"file":"docs/plans/engine-small-work.md","onMain":185,"atGate":2,"running":11,"notStarted":13,"rows":[],"onMainUnmarked":["R53","T6","V6","T6"]} ] },
        { "root": "StrengthArchitect-/docs/plans/database-shape.md", "kind": "file", "staleRows": [],
          "progress": [ {"file":"docs/plans/database-shape.md","onMain":23,"atGate":0,"running":0,"notStarted":3,"rows":[],"onMainUnmarked":[]} ] } ] } ] }
    """

    static func engine() throws -> SeatRecord {
        try #require(SeatState(try JSONValue.parse(Self.engineReadout))?.seats.first)
    }

    static func text(_ onMain: Int, of total: Int, atGate: Int = 0, built: Int = 0, running: Int = 0) -> String {
        var parts = [String(localized: "\(onMain) of \(total) on main", bundle: AppBuild.resources)]
        if atGate > 0 { parts.append(String(localized: "\(atGate) at the gate", bundle: AppBuild.resources)) }
        if built > 0 { parts.append(String(localized: "\(built) built", bundle: AppBuild.resources)) }
        if running > 0 { parts.append(String(localized: "\(running) running", bundle: AppBuild.resources)) }
        return parts.joined(separator: " · ")
    }

    // MARK: Decoding

    @Test func decodesEachFileItsParentsAndTheUnmarkedRows() throws {
        let plans = try Self.engine().plans
        let files = try #require(plans[0].progress)
        #expect(files.count == 8)
        #expect(plans[0].progressTotal == nil)
        let step5 = files[7]
        #expect(step5.file == "docs/plans/engine-command-calls/step5-reply-runbook.md")
        #expect(step5.counts == SeatProgressCounts(onMain: 108, atGate: 3, running: 8, notStarted: 50))
        #expect(step5.rows.count == 14)
        #expect(step5.rows[0] == SeatRowProgress(row: "E10-sink", pieces: SeatProgressCounts(onMain: 21, atGate: 2, running: 0, notStarted: 7)))
        #expect(step5.onMainUnmarked == ["E10", "E10-membership"])
        #expect(files[4].onMainUnmarked.count == 9)
    }

    @Test func everyProgressFieldMayBeMissing() throws {
        let plans = try #require(SeatRecord(try JSONValue.parse("""
        { "seat": "Engine", "plans": [
            { "root": "a", "kind": "directory" },
            { "root": "b.md", "kind": "file", "progressTotal": { "onMain": 3, "notStarted": 1 },
              "progress": [ { "file": "docs/plans/b.md", "running": 2 },
                            { "onMain": 1 },
                            { "file": "docs/plans/c.md", "onMain": 1, "rows": [ { "row": "C1", "onMain": 1, "atGate": 1 }, { "pieces": {} } ] } ] } ] }
        """))).plans
        // An older readout: neither field.
        #expect(plans[0].progress == nil)
        #expect(plans[0].progressTotal == nil)
        // A total lacking counts reads them as 0; a file lacking its lists reads them as empty; a file without a
        // name and a row without an ID are dropped; a row's counts beside its ID are read when `pieces` is missing.
        #expect(plans[1].progressTotal == SeatProgressCounts(onMain: 3, notStarted: 1))
        #expect(plans[1].progress == [
            SeatFileProgress(file: "docs/plans/b.md", counts: SeatProgressCounts(running: 2)),
            SeatFileProgress(file: "docs/plans/c.md", counts: SeatProgressCounts(onMain: 1),
                             rows: [SeatRowProgress(row: "C1", pieces: SeatProgressCounts(onMain: 1, atGate: 1))]),
        ])
    }

    @Test func builtIsReadWhereverTheOtherCountsAreAndMissingReadsAsZero() throws {
        let plans = try #require(SeatRecord(try JSONValue.parse("""
        { "seat": "Engine", "plans": [
            { "root": "a.md", "kind": "file",
              "progressTotal": { "onMain": 5, "atGate": 1, "built": 40, "running": 3, "notStarted": 2 },
              "progress": [ { "file": "docs/plans/a.md", "onMain": 5, "atGate": 1, "built": 40, "running": 3, "notStarted": 2,
                              "rows": [ { "row": "A1", "pieces": { "onMain": 1, "built": 2, "running": 1 } } ] } ] },
            { "root": "b.md", "kind": "file",
              "progressTotal": { "onMain": 5, "atGate": 1, "running": 3, "notStarted": 2 },
              "progress": [ { "file": "docs/plans/b.md", "built": -1, "running": 1 },
                            { "file": "docs/plans/c.md", "built": "seven", "running": 1 } ] } ] }
        """))).plans
        // The member in the total, beside a file's counts and in a row's pieces.
        #expect(plans[0].progressTotal == SeatProgressCounts(onMain: 5, atGate: 1, built: 40, running: 3, notStarted: 2))
        let file = try #require(plans[0].progress?.first)
        #expect(file.counts.built == 40)
        #expect(file.rows == [SeatRowProgress(row: "A1", pieces: SeatProgressCounts(onMain: 1, built: 2, running: 1))])
        // A readout without the member, or with one that is not a whole count, reads it as 0.
        #expect(plans[1].progressTotal == SeatProgressCounts(onMain: 5, atGate: 1, running: 3, notStarted: 2))
        #expect(plans[1].progress?.map(\.counts.built) == [0, 0])
    }

    // MARK: The whole plan's counts

    @Test func theTotalAndTheSumCountBuiltRows() throws {
        let a = SeatProgressCounts(onMain: 5, atGate: 1, built: 40, running: 3, notStarted: 2)
        #expect(a.total == 51)
        #expect(SeatProgressCounts(onMain: 5, atGate: 1, running: 3, notStarted: 2).total == 11)
        let b = SeatProgressCounts(onMain: 1, built: 7, running: 1)
        #expect(a + b == SeatProgressCounts(onMain: 6, atGate: 1, built: 47, running: 4, notStarted: 2))
        // A folder plan without a readout total sums its files' built rows, STATUS.md left out as before.
        let plan = SeatPlan(root: "docs/plans/x", kind: .directory, progress: [
            SeatFileProgress(file: "docs/plans/x/STATUS.md", counts: SeatProgressCounts(built: 9)),
            SeatFileProgress(file: "docs/plans/x/one.md", counts: a),
            SeatFileProgress(file: "docs/plans/x/two.md", counts: b),
        ])
        #expect(SeatsPage.totalCounts(plan) == a + b)
        #expect(SeatsPage.planProgress(plan)?.total.text == Self.text(6, of: 60, atGate: 1, built: 47, running: 4))
    }

    @Test func theTotalIsTheReadoutsElseTheOneFileElseTheFilesButStatus() throws {
        let plans = try Self.engine().plans
        // Several files, no total: the seven files but STATUS.md.
        #expect(SeatsPage.totalCounts(plans[0]) == SeatProgressCounts(onMain: 332, atGate: 4, running: 24, notStarted: 65))
        // One file, no total: that file.
        #expect(SeatsPage.totalCounts(plans[1]) == SeatProgressCounts(onMain: 185, atGate: 2, running: 11, notStarted: 13))
        // The readout's total wins over the files.
        let given = SeatProgressCounts(onMain: 300, atGate: 4, running: 24, notStarted: 60)
        let withTotal = SeatPlan(root: plans[0].root, kind: .directory, progress: plans[0].progress, progressTotal: given)
        #expect(SeatsPage.totalCounts(withTotal) == given)
        // No progress at all: nothing; an empty list: nothing.
        #expect(SeatsPage.totalCounts(SeatPlan(root: "a", kind: .directory)) == nil)
        #expect(SeatsPage.totalCounts(SeatPlan(root: "a", kind: .directory, progress: [])) == nil)
    }

    // MARK: The derived lines

    @Test func theCountsNameOnlyTheStatesThatHaveRows() {
        #expect(SeatsPage.progressText(SeatProgressCounts(onMain: 108, atGate: 2, running: 8, notStarted: 51))
                == Self.text(108, of: 169, atGate: 2, running: 8))
        #expect(SeatsPage.progressText(SeatProgressCounts(onMain: 23, notStarted: 3)) == Self.text(23, of: 26))
        #expect(SeatsPage.progressText(SeatProgressCounts(onMain: 4, running: 1)) == Self.text(4, of: 5, running: 1))
        #expect(SeatsPage.progressText(SeatProgressCounts(notStarted: 2)) == Self.text(0, of: 2))
    }

    @Test func builtRowsSitBetweenTheGateAndRunningInTheText() {
        // Built 0: the line is today's.
        #expect(SeatsPage.progressText(SeatProgressCounts(onMain: 108, atGate: 2, built: 0, running: 8, notStarted: 51))
                == Self.text(108, of: 169, atGate: 2, running: 8))
        #expect(SeatsPage.progressText(SeatProgressCounts(onMain: 108, atGate: 2, built: 40, running: 8, notStarted: 51))
                == Self.text(108, of: 209, atGate: 2, built: 40, running: 8))
        #expect(SeatsPage.progressText(SeatProgressCounts(onMain: 3, built: 57)) == Self.text(3, of: 60, built: 57))
    }

    @Test func theBarFillsItsWidthAndEveryStateWithRowsShows() {
        func sum(_ bar: SeatProgressBar) -> CGFloat { bar.onMain + bar.atGate + bar.running + bar.notStarted }
        let even = SeatsPage.progressBar(SeatProgressCounts(onMain: 1, atGate: 1, running: 1, notStarted: 1))
        #expect(even == SeatProgressBar(onMain: 30, atGate: 30, running: 30, notStarted: 30))
        // 2 at the gate of 425 would be half a point; it gets the minimum, taken off the widest.
        let engine = SeatsPage.progressBar(SeatProgressCounts(onMain: 332, atGate: 2, running: 24, notStarted: 67))
        #expect(engine.atGate == SeatsPage.barMinimum)
        #expect(abs(sum(engine) - SeatsPage.barWidth) < 0.001)
        #expect(engine.onMain < SeatsPage.barWidth * 332 / 425)
        let done = SeatsPage.progressBar(SeatProgressCounts(onMain: 16))
        #expect(done == SeatProgressBar(onMain: SeatsPage.barWidth))
        #expect(SeatsPage.progressBar(SeatProgressCounts()) == SeatProgressBar())
    }

    @Test func theBarFillsItsWidthWithFiveSegments() {
        func sum(_ bar: SeatProgressBar) -> CGFloat { bar.onMain + bar.atGate + bar.built + bar.running + bar.notStarted }
        let even = SeatsPage.progressBar(SeatProgressCounts(onMain: 1, atGate: 1, built: 1, running: 1, notStarted: 1))
        #expect(even == SeatProgressBar(onMain: 24, atGate: 24, built: 24, running: 24, notStarted: 24))
        // The reported plan: most rows built, a few running; every state shows and the five fill the bar.
        let engine = SeatsPage.progressBar(SeatProgressCounts(onMain: 332, atGate: 2, built: 57, running: 1, notStarted: 67))
        #expect(engine.atGate == SeatsPage.barMinimum)
        #expect(engine.running == SeatsPage.barMinimum)
        #expect(engine.built > engine.running)
        #expect(abs(sum(engine) - SeatsPage.barWidth) < 0.001)
        // Built 0: the four segments are today's.
        #expect(SeatsPage.progressBar(SeatProgressCounts(onMain: 332, atGate: 2, built: 0, running: 24, notStarted: 67))
                == SeatsPage.progressBar(SeatProgressCounts(onMain: 332, atGate: 2, running: 24, notStarted: 67)))
        #expect(SeatsPage.progressBar(SeatProgressCounts(built: 3)) == SeatProgressBar(built: SeatsPage.barWidth))
    }

    @Test func aFolderPlanHasItsTotalTheUnmarkedRowsAndEachFile() throws {
        let progress = try #require(SeatsPage.planProgress(try Self.engine().plans[0]))
        #expect(progress.total.text == Self.text(332, of: 425, atGate: 4, running: 24))
        #expect(progress.total.bar == SeatsPage.progressBar(SeatProgressCounts(onMain: 332, atGate: 4, running: 24, notStarted: 65)))
        // Nine in step 2, one in step 4, two in step 5, named on hover file by file.
        #expect(progress.unmarked == String(localized: "\(12) rows landed, plan not updated", bundle: AppBuild.resources))
        #expect(progress.unmarkedRows == """
        step2-plans-runbook.md: D2-readers-selected-positions, D2-readers-accepted-rows, D2-readers-accessory-operands, \
        D2-readers-session-regulation, D2-readers-finish-source, D2-readers-full-finish, D2-readers-scheme-source, \
        D2-readers-identity-interning, D2-readers-revision-source
        step4-build-interior-runbook.md: I9
        step5-reply-runbook.md: E10, E10-membership
        """)
        #expect(progress.filesLabel == String(localized: "\(8) files", bundle: AppBuild.resources))

        // Every file in the readout's order, named under the folder and opened from the workspace root.
        #expect(progress.files.map(\.name) == ["STATUS.md", "designs/build-result-whole.md", "designs/catalogue-admission.md",
                                               "lifetimes-runbook.md", "step2-plans-runbook.md", "step3-staging-runbook.md",
                                               "step4-build-interior-runbook.md", "step5-reply-runbook.md"])
        #expect(progress.files[7].path == "StrengthArchitect-/docs/plans/engine-command-calls/step5-reply-runbook.md")
        #expect(progress.files[7].line.text == Self.text(108, of: 169, atGate: 3, running: 8))
        #expect(progress.files[5].line.text == Self.text(16, of: 16))

        // Parents neither all on main nor all not started: both of step 2's, 11 of step 5's 14.
        #expect(progress.files[4].parents.map(\.row) == ["D2", "D2.F"])
        #expect(progress.files[7].parents.map(\.row) == ["E10-sink", "E10-build-admission", "E10-accessory-choice",
                                                         "E10-athlete-facts", "E10-build-output", "E10-calendar",
                                                         "E10-member-writer", "E10-off-plan", "E10-revision-assembly",
                                                         "E10-revision-edits", "E10-work-safety"])
        #expect(progress.files[7].parents[0].line.text == Self.text(21, of: 30, atGate: 2))
        #expect(progress.files.filter { $0.parents.isEmpty }.count == 6)
    }

    @Test func aFilePlanHasOneLineAndNoDisclosure() throws {
        let plans = try Self.engine().plans
        let small = try #require(SeatsPage.planProgress(plans[1]))
        #expect(small.total.text == Self.text(185, of: 211, atGate: 2, running: 11))
        // T6 is listed twice and counted once.
        #expect(small.unmarked == String(localized: "\(3) rows landed, plan not updated", bundle: AppBuild.resources))
        #expect(small.unmarkedRows == "R53, T6, V6")
        #expect(small.filesLabel == nil)
        #expect(small.files.isEmpty)
        // Nothing unmarked: no warning.
        let database = try #require(SeatsPage.planProgress(plans[2]))
        #expect(database.total.text == Self.text(23, of: 26))
        #expect(database.unmarked == nil)
        #expect(SeatsPage.unmarkedText(1) == String(localized: "1 row landed, plan not updated", bundle: AppBuild.resources))
    }

    @Test func aPlanWithoutProgressOrRowsShowsNothing() {
        #expect(SeatsPage.planProgress(SeatPlan(root: "a", kind: .directory)) == nil)
        #expect(SeatsPage.planProgress(SeatPlan(root: "a.md", kind: .file,
                                                progress: [SeatFileProgress(file: "docs/plans/a.md", counts: SeatProgressCounts())])) == nil)
        // A file outside the folder keeps its whole path and opens nothing.
        let outside = SeatsPage.fileLine(SeatFileProgress(file: "docs/elsewhere/x.md", counts: SeatProgressCounts(onMain: 1)),
                                         plan: SeatPlan(root: "docs/plans/streams", kind: .directory))
        #expect(outside.name == "docs/elsewhere/x.md")
        #expect(outside.path == nil)
        // A workspace folder whose files are named from the same root.
        let inside = SeatsPage.fileLine(SeatFileProgress(file: "docs/plans/streams/engine-status.md", counts: SeatProgressCounts(onMain: 1)),
                                        plan: SeatPlan(root: "docs/plans/streams/", kind: .directory))
        #expect(inside.path == "docs/plans/streams/engine-status.md")
    }

    /// The store derives the lines when a readout differs and clears them with the readout; the page's blocks carry
    /// them on their plans.
    @Test func theStoreDerivesTheLinesOncePerReadout() async throws {
        let seats = SeatsModel()
        let plugin = FakeInboxPlugin(["seat_state": try JSONValue.parse(Self.engineReadout)])
        await seats.refresh(client: InboxClient(transport: plugin))
        let expected = SeatsPage.progress(seats.state)
        #expect(expected.count == 3)
        #expect(seats.planProgress == expected)

        // The timestamp still advances, while the same readout leaves the lines and worker names alone.
        nonisolated(unsafe) var notified = false
        withObservationTracking {
            _ = seats.planProgress
            _ = seats.workerRuns
        } onChange: { notified = true }
        let nextReadAt = SeatCardTests.now
        await seats.refresh(client: InboxClient(transport: plugin), now: nextReadAt)
        #expect(!notified)
        #expect(seats.readAt == nextReadAt)

        let page = SeatsPage.content(state: seats.state, progress: seats.planProgress, stateError: nil, readAt: nil,
                                     inboxSeats: [], conversations: [], checks: [:], confirming: nil,
                                     session: { _ in nil }, runningWorkers: { _ in 0 }, now: SeatCardTests.now)
        #expect(page.cards[0].plans.map(\.progress) == [
            expected[SeatsPage.progressKey(seat: "Engine", root: "StrengthArchitect-/docs/plans/engine-command-calls")],
            expected[SeatsPage.progressKey(seat: "Engine", root: "StrengthArchitect-/docs/plans/engine-small-work.md")],
            expected[SeatsPage.progressKey(seat: "Engine", root: "StrengthArchitect-/docs/plans/database-shape.md")],
        ])

        await seats.refresh(client: nil)
        #expect(seats.planProgress.isEmpty)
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

    @Test func notesWorkerSessionsTheLookupLacksAsTheyArrive() async throws {
        let model = AppModel(testHosts: [])
        await model.seats.refresh(client: InboxClient(transport: FakeInboxPlugin(["seat_state": try JSONValue.parse(Self.readout)])))
        for agent in [
            Self.worker("w1", title: "sa-worker:1"),
            Self.worker("w8", title: "sa-worker:8"),
            Self.worker("w9", title: "bl-worker:9"),
            Self.worker("s1", title: "Engine"),
            InboxModelTests.session("w7", ["title": "sa-worker:7", "archivedAt": "2026-12-03T10:00:00Z"]),
        ] { model.noteSessionArrived(agent) }
        #expect(model.seats.unknownWorkers == ["w8", "w9"])
    }

    /// The host passes on a session that is new to it or whose title changed, and nothing else.
    @Test func theHostPassesOnNewSessionsAndChangedTitles() {
        let host = HostStore(offer: .direct(serverId: "worker-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "worker-test", clientId: "test", appVersion: "test")
        let model = AppModel(testHosts: [host])
        host.agents["w8"] = Self.worker("w8", title: "Untitled")
        // The same title again: not passed on.
        host.acceptAgentSnapshot(Self.worker("w8", title: "Untitled"))
        #expect(model.seats.unknownWorkers.isEmpty)
        // Renamed to a worker's title: passed on and noted.
        host.acceptAgentSnapshot(Self.worker("w8", title: "sa-worker:8"))
        #expect(model.seats.unknownWorkers == ["w8"])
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

#if os(macOS)
/// The Seats page in the real views, in a window that never shows: four seats with six plans each.
@MainActor @Suite struct SeatsLayoutTests {
    static func readout() -> JSONValue {
        let seats: [JSONValue] = ["Engine", "App", "Tooling", "Decisions"].map { seat in
            let plans: [JSONValue] = (1...6).map { i in
                let product = i % 2 == 0
                let root = (product ? "StrengthArchitect-/docs/plans/" : "docs/plans/") + "\(seat.lowercased())-plan-\(i)" + (i % 3 == 0 ? ".md" : "")
                let stale: [JSONValue] = (0..<(5 + i % 3)).map { r in
                    ["runDirectory": .string("runs/\(seat)/item-\(i)-\(r)"), "plan": .string(root), "row": .string("R\(i)\(r)"),
                     "returnedAt": "2026-12-04T09:12:00Z"]
                }
                return ["root": .string(root), "kind": .string(i % 3 == 0 ? "file" : "directory"), "staleRows": .array(stale)]
            }
            var record: [String: JSONValue] = ["seat": .string(seat), "agentId": .string(seat.lowercased()), "plans": .array(plans)]
            if seat == "Engine" { record["coordinator"] = ["agentId": "dispatcher"] }
            return .object(record)
        }
        return ["schema": "seat.state.v1", "seats": .array(seats)]
    }

    @Test func fourSeatsWithSixPlansEachLayOutAndSettle() async throws {
        let host = InboxConversationTests.host()
        for seat in ["engine", "app", "tooling", "decisions"] {
            host.agents[seat] = InboxModelTests.session(seat, ["status": seat == "engine" ? "running" : "idle",
                                                               "updatedAt": "2026-12-04T08:00:00Z"])
        }
        host.agents["dispatcher"] = InboxModelTests.session("dispatcher", [
            "model": "dispatch-model", "status": "running",
            "lastUsage": ["contextWindowUsedTokens": 30_000, "contextWindowMaxTokens": 100_000],
        ])
        host.childSummaries["w1"] = ChildSessionSummary(id: "w1", parentAgentId: "engine", status: .running, bucket: .running)
        let model = AppModel(testHosts: [host])
        let plugin = FakeInboxPlugin(["list": InboxModelTests.listJSON([("w-1", "waiting_on_you"), ("w-2", "waiting_on_seat")]),
                                      "seat_state": Self.readout()])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        await model.seats.refresh(client: InboxClient(transport: plugin))
        await model.seats.startCheck(seat: "App", client: InboxClient(transport: FakeInboxPlugin(["seat_health": ["started": true]])))

        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: SeatsView().environment(model).frame(width: 1000, height: 700))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        defer { window.contentView = nil; window.close() }

        // Each layout returns: a pass that never ended would hang here.
        let started = Date()
        for _ in 0..<20 {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(await InboxConversationTests.until { model.seatsPage.cards.count == 4 })
        #expect(model.seatsPage.cards.map(\.plans.count) == [6, 6, 6, 6])
        #expect(model.seatsPage.cards[0].coordinatorSession?.session?.agentId == "dispatcher")
        #expect(model.seatsPage.cards[1].check != .ready)

        // The selected project's detail is the wider pane in this 1000-point window.
        let panes = InboxConversationTests.scrollViews(in: view)
        let scroll = try #require(panes.first { $0.frame.width > 500 })
        let height = scroll.documentView?.frame.height ?? 0
        #expect(height > 700, "document height \(height)")
        let page = model.seatsPage
        for _ in 0..<10 {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(model.seatsPage == page)

        // Scroll to the end of the selected project and verify the last project also mounts.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, height - 700)))
        for _ in 0..<10 {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(15))
        }
        let last = try #require(page.cards.last)
        model.seats.workshop.select(last.id)
        view.layoutSubtreeIfNeeded()
        #expect(model.seats.workshop.detail?.card.id == last.id)
        #expect(Date().timeIntervalSince(started) < 15)

        if let out = ProcessInfo.processInfo.environment["PASEO_SEATS_PNG"] {
            scroll.contentView.scroll(to: .zero)
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out))
        }
    }
}

/// The Seats page with Engine's progress, in the real views, in a window that never shows.
@MainActor @Suite(.serialized) struct SeatsProgressLayoutTests {
    func pump(_ view: NSView, _ duration: Duration) async {
        let deadline = ContinuousClock.now.advanced(by: duration)
        repeat {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
    }

    /// Once the blocks are drawn, an update to a session that is no seat runs no body of the page; an update to the
    /// seat's own session runs its block and not its plans' progress.
    @Test func anUnrelatedUpdateRunsNoBodyOfThePage() async throws {
        let host = InboxConversationTests.host()
        host.agents["engine"] = InboxModelTests.session("engine", ["status": "running"])
        host.agents["other"] = InboxModelTests.session("other", ["status": "idle", "title": "Other"])
        let model = AppModel(testHosts: [host])
        let plugin = FakeInboxPlugin(["list": InboxModelTests.listJSON([("w-1", "waiting_on_you")]),
                                      "seat_state": try JSONValue.parse(SeatProgressTests.engineReadout)])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        await model.seats.refresh(client: InboxClient(transport: plugin))

        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: SeatsView().environment(model).frame(width: 1000, height: 700))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        defer { window.contentView = nil; window.close(); DailyUseBodyCounters.counts = nil }

        DailyUseBodyCounters.counts = .init()
        #expect(await InboxConversationTests.until {
            view.layoutSubtreeIfNeeded()
            return model.seatsPage.cards.first?.plans.compactMap(\.progress).count == 3
        })
        await pump(view, .milliseconds(300))
        // Engine's three plans drew their progress.
        #expect((DailyUseBodyCounters.counts?.seatPlanProgress ?? 0) >= 3)
        let page = model.seatsPage

        DailyUseBodyCounters.counts = .init()
        host.agents["other"] = InboxModelTests.session("other", ["status": "running", "title": "Other"])
        host.agents["newcomer"] = InboxModelTests.session("newcomer", ["status": "running"])
        await pump(view, .milliseconds(400))
        let unrelated = DailyUseBodyCounters.counts ?? .init()
        #expect(unrelated.seatCards == 0)
        #expect(unrelated.seatCard == 0)
        #expect(unrelated.seatPlanProgress == 0)
        #expect(model.seatsPage == page)

        // The seat's own turn ending redraws its block, and its progress, whose inputs are the same, not again.
        DailyUseBodyCounters.counts = .init()
        host.agents["engine"] = InboxModelTests.session("engine")
        await pump(view, .milliseconds(400))
        let own = DailyUseBodyCounters.counts ?? .init()
        #expect(own.seatCard > 0)
        #expect(own.seatPlanProgress == 0)

        if let out = ProcessInfo.processInfo.environment["PASEO_SEATPROGRESS_PAGE_PNG"] {
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out))
        }
    }

    /// The disclosure opened: every file and its parents still being built lay out, and the layout settles.
    @Test func theOpenDisclosureDrawsEachFileAndItsParents() async throws {
        let progress = try #require(SeatsPage.planProgress(try SeatProgressTests.engine().plans[0]))
        let model = AppModel(testHosts: [])
        // Counted from before the view is mounted: the hosting view draws as it is attached.
        DailyUseBodyCounters.counts = .init()
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let root = SeatPlanProgressView(progress: progress, seatAgentId: "engine", showsFiles: true)
            .padding(20).frame(width: 900, height: 600, alignment: .topLeading).background(Theme.surface0)
        let view = NSHostingView(rootView: root.environment(model))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        defer { window.contentView = nil; window.close(); DailyUseBodyCounters.counts = nil }

        let started = Date()
        await pump(view, .milliseconds(300))
        #expect(Date().timeIntervalSince(started) < 5)
        // Eight files and their 13 parents.
        #expect((DailyUseBodyCounters.counts?.seatProgressRows ?? 0) >= 21)
        // Laid out, it holds still.
        DailyUseBodyCounters.counts = .init()
        await pump(view, .milliseconds(200))
        #expect(DailyUseBodyCounters.counts?.seatPlanProgress == 0)

        if let out = ProcessInfo.processInfo.environment["PASEO_SEATPROGRESS_PNG"] {
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out))
        }
    }
}
#endif
