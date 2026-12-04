import Foundation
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
        #expect(blocks == [SeatsPage.Seat(name: "Ustad", agentId: "ustad", record: nil),
                           SeatsPage.Seat(name: "Engine", agentId: "engine-old", record: nil),
                           SeatsPage.Seat(name: "Decisions", agentId: "decisions", record: nil)])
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
        SeatsPage.content(state: state, stateError: nil, readAt: nil, inboxSeats: [], conversations: conversations,
                          checks: checks, confirming: confirming,
                          session: { id in id.flatMap { sessions[$0] }.map { (serverId: "winbox", agent: $0) } },
                          runningWorkers: { running[$0.agentId] ?? 0 }, now: now)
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
        #expect(card.session == AgentRef(serverId: "winbox", agentId: "engine"))
        #expect(card.status == SeatsPage.statusText(.running(turnStartedAt: SeatStateRecordTests.date("2026-12-04T09:42:00Z")), now: Self.now))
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
        #expect(tooling.session == nil)
        #expect(tooling.bucket == nil)
        #expect(tooling.status == String(localized: "no session", bundle: AppBuild.resources))
        #expect(tooling.workers == nil)
        #expect(tooling.conversations.map(\.id) == ["w-2"])
        #expect(tooling.plans.map(\.stale) == [[]])
        #expect(tooling.plans[0].staleHeading == String(localized: "Results not yet written into the plan", bundle: AppBuild.resources))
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
        #expect(await InboxConversationTests.until { model.seatsPage.cards[0].status == String(localized: "idle", bundle: AppBuild.resources) })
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
                let stale: [JSONValue] = (0..<(i % 3)).map { r in
                    ["runDirectory": .string("runs/\(seat)/item-\(i)-\(r)"), "plan": .string(root), "row": .string("R\(i)\(r)"),
                     "returnedAt": "2026-12-04T09:12:00Z"]
                }
                return ["root": .string(root), "kind": .string(i % 3 == 0 ? "file" : "directory"), "staleRows": .array(stale)]
            }
            return ["seat": .string(seat), "agentId": .string(seat.lowercased()), "plans": .array(plans)]
        }
        return ["schema": "seat.state.v1", "seats": .array(seats)]
    }

    @Test func fourSeatsWithSixPlansEachLayOutAndSettle() async throws {
        let host = InboxConversationTests.host()
        for seat in ["engine", "app", "tooling", "decisions"] {
            host.agents[seat] = InboxModelTests.session(seat, ["status": seat == "engine" ? "running" : "idle",
                                                               "updatedAt": "2026-12-04T08:00:00Z"])
        }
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
        #expect(model.seatsPage.cards[1].check != .ready)

        // The blocks fill more than the window, and the page holds still once laid out: no layout writes state.
        let scroll = try #require(InboxConversationTests.scrollViews(in: view).first)
        let height = scroll.documentView?.frame.height ?? 0
        #expect(height > 700, "document height \(height)")
        let page = model.seatsPage
        for _ in 0..<10 {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(model.seatsPage == page)

        // Scrolled to the end, the last seat's rows lay out too.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, height - 700)))
        for _ in 0..<10 {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(15))
        }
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
#endif
