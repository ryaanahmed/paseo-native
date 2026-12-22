#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// Measures synchronous passes separately from main-queue delays and RPC wall time.
@MainActor @Suite(.serialized) struct SeatsStallTests {
    @Test func largeReadoutKeepsRefreshMainWorkShort() async throws {
        let output = Self.readout()
        let changed = Self.readout(staleRows: 3)
        let plugin = FakeInboxPlugin(["seat_state": output])
        let client = InboxClient(transport: plugin)
        let seats = SeatsModel()
        let now = Date(timeIntervalSince1970: 1000)

        for (index, sample) in [("initial", output), ("equal", output), ("changed", changed)].enumerated() {
            let (label, wire) = sample
            await plugin.set("seat_state", wire)
            let readAt = now.addingTimeInterval(Double(index))
            var mainWork: Duration?
            await seats.refresh(client: client, now: readAt) { mainWork = $0 }
            let elapsed = try #require(mainWork)
            print("SEATS refresh main \(label)=\(elapsed)")
            #expect(elapsed < .milliseconds(20), "Main-actor refresh work for \(label)")
            #expect(seats.readAt == readAt)
            #expect(seats.planProgress.count == 40)
            #expect(seats.workerRuns.count == 200)
            #expect(seats.state?.seats.first?.plans.first?.staleRows?.count == (label == "changed" ? 3 : 2))
        }
    }

    @Test func largeReadoutAndWheelScroll() async throws {
        let clock = ContinuousClock()
        let output = Self.readout()
        let bytes = try JSONEncoder().encode(output)
        let host = InboxConversationTests.host()
        for seat in 1...4 {
            let id = "seat-\(seat)"
            host.agents[id] = InboxModelTests.session(id, ["status": "running", "updatedAt": "2026-12-05T08:00:00Z"])
            for worker in 1...50 {
                let childId = "\(id)-run-\(worker)"
                let active = worker <= 10
                host.childSummaries[childId] = ChildSessionSummary(id: childId, parentAgentId: id,
                                                                   status: active ? .running : .idle,
                                                                   bucket: active ? .running : .done)
            }
        }
        let model = AppModel(testHosts: [host])
        let plugin = FakeInboxPlugin(["seat_state": output, "list": InboxModelTests.listJSON([])])
        let client = InboxClient(transport: plugin)
        await model.inbox.refresh(target: host.id, client: client)
        model.destination = .seats
        model.keyboard.pane = .main
        model.keyboard.seatRow = "Seat 1"
        let elapsed = clock.now
        await model.seats.refresh(client: client)
        print("SEATS refresh wall: \(clock.now - elapsed), wire bytes: \(bytes.count)")
        let state = try #require(model.seats.state)
        #expect(state.seats.count == 4)
        #expect(state.seats.flatMap(\.plans).count == 40)
        #expect(state.seats.flatMap(\.plans).flatMap { $0.progress ?? [] }.count == 400)
        #expect(model.seats.workerRuns.count == 200)
        #expect(model.seats.planProgress.count == 40)

        // Force decode, progress and lookup onto main for comparison. Only page assembly runs there in the app.
        let wireDecode = try clock.measure { _ = try JSONDecoder().decode(JSONValue.self, from: bytes) }
        let stateDecode = clock.measure { _ = SeatState(output) }
        let progress = clock.measure { _ = SeatsPage.progress(state) }
        let lookup = clock.measure { _ = WorkerNaming.runs(state) }
        let page = clock.measure { model.seatsPage = model.makeSeatsPage() }
        print("SEATS forced-main wireDecode=\(wireDecode) stateDecode=\(stateDecode)")
        print("SEATS main progress=\(progress) workerLookup=\(lookup) pagePublish=\(page)")

        let frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        let window = offscreenWindow(contentRect: frame, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: SeatsView().environment(model))
        view.sizingOptions = []
        defer { window.contentView = nil; window.close() }
        let attach = clock.measure {
            window.contentView = view
            view.frame = frame
        }
        let mountLayout = clock.measure { view.layoutSubtreeIfNeeded() }
        let mountQueue = await Self.mainQueueDelay()
        let paint = clock.measure { view.displayIfNeeded() }
        print("SEATS attach=\(attach) mountLayout=\(mountLayout) mountQueue=\(mountQueue) paint=\(paint)")
        // The selected project's detail is the wider pane in this 1000-point window.
        let panes = InboxConversationTests.scrollViews(in: view)
        let scroll = try #require(panes.first { $0.frame.width > 500 })
        let initialOffset = scroll.contentView.bounds.minY
        let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                     wheelCount: 1, wheel1: -280, wheel2: 0, wheel3: 0))
        let wheel = try #require(NSEvent(cgEvent: cg))
        var longestPass: Duration = .zero
        var longestQueue: Duration = .zero
        var longestWakeDelay: Duration = .zero
        await plugin.set("seat_state", Self.readout(staleRows: 3))
        for step in 0..<16 {
            let pass = clock.measure {
                scroll.scrollWheel(with: wheel)
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
            }
            longestPass = max(longestPass, pass)
            let queue = await Self.mainQueueDelay()
            longestQueue = max(longestQueue, queue)
            if step == 6 {
                let started = clock.now
                await model.seats.refresh(client: client)
                print("SEATS changed refresh wall: \(clock.now - started)")
            }
            let wakeAt = clock.now + .milliseconds(20)
            try await clock.sleep(until: wakeAt)
            longestWakeDelay = max(longestWakeDelay, clock.now - wakeAt)
            longestPass = max(longestPass, clock.measure { view.layoutSubtreeIfNeeded() })
        }
        print("SEATS wheel maxPass=\(longestPass) maxQueue=\(longestQueue) maxWakeDelay=\(longestWakeDelay) offset=\(scroll.contentView.bounds.minY)")
        #expect(scroll.contentView.bounds.minY > initialOffset + 700)
        #expect(await InboxConversationTests.until { model.seatsPage.cards.first?.plans.first?.stale.count == 3 })

        // Draw an open disclosure for one of the same plans using the production progress view.
        let plan = try #require(model.seatsPage.cards.first?.plans.first?.progress)
        #expect(plan.files.count == 10)
        #expect(plan.files.flatMap(\.parents).count == 60)
        let expanded = NSHostingView(rootView: SeatPlanProgressView(progress: plan, seatAgentId: "seat-1", showsFiles: true)
            .environment(model))
        expanded.sizingOptions = []
        DailyUseBodyCounters.counts = .init()
        defer { DailyUseBodyCounters.counts = nil }
        let disclosure = clock.measure {
            window.contentView = expanded
            expanded.frame = frame
            expanded.layoutSubtreeIfNeeded()
        }
        print("SEATS expanded plan mount=\(disclosure)")
        #expect((DailyUseBodyCounters.counts?.seatProgressRows ?? 0) >= 70)
    }

    private static func mainQueueDelay() async -> Duration {
        let start = ContinuousClock.now
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume(returning: ContinuousClock.now - start) }
        }
    }

    private static func readout(staleRows: Int = 2) -> JSONValue {
        let seats: [JSONValue] = (1...4).map { seat in
            let plans: [JSONValue] = (1...10).map { plan in
                let root = "docs/plans/seat-\(seat)-plan-\(plan)"
                let progress: [JSONValue] = (1...10).map { file in
                    let rows: [JSONValue] = (1...6).map { row in
                        ["row": .string("R\(row)"), "pieces": ["onMain": 2, "atGate": 1, "running": 1, "notStarted": 2]]
                    }
                    return ["file": .string("\(root)/implementation-step-\(file).md"), "onMain": 12, "atGate": 6,
                            "running": 6, "notStarted": 12, "rows": .array(rows), "onMainUnmarked": ["R3.1", "R4.2"]]
                }
                let stale: [JSONValue] = (1...staleRows).map { row in
                    ["runDirectory": .string("runs/seat-\(seat)/plan-\(plan)-row-\(row)"), "plan": .string(root),
                     "row": .string("R\(row)"), "returnedAt": "2026-12-05T09:12:00Z"]
                }
                return ["root": .string(root), "kind": "directory", "progress": .array(progress), "staleRows": .array(stale)]
            }
            let runs: [JSONValue] = (1...50).map { run in
                let name = "seat-\(seat)-run-\(run)"
                return ["agentId": .string(name), "name": .string(name), "runDirectory": .string("runs/\(name)"),
                        "plan": .string("docs/plans/seat-\(seat)-plan-1"), "row": .string("R\(run)"),
                        "outcome": "Implement the plan row and verify the result with its existing tests.",
                        "job": "module", "startedAt": "2026-12-05T09:00:00Z", "completedAt": "2026-12-05T09:12:00Z"]
            }
            return ["seat": .string("Seat \(seat)"), "agentId": .string("seat-\(seat)"),
                    "plans": .array(plans), "openRuns": .array(Array(runs.prefix(10))),
                    "settledRuns24h": .array(Array(runs.dropFirst(10)))]
        }
        return ["schema": "seat.state.v1", "generatedAt": "2026-12-05T09:30:00Z", "seats": .array(seats)]
    }
}
#endif
