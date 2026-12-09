import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI
#if arch(arm64)
import StallSampling
#endif

/// The stall recorder: a main thread held past five seconds leaves a line with the state counted
/// inside the stall and a recovery line with its length; healthy running writes nothing; the file
/// keeps its last 200 lines. Each test writes to its own temporary directory, never to
/// `~/Library/Logs/Paseo Native/`.
@Suite(.serialized) @MainActor struct StallRecorderTests {
    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "stall-recorder-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private static func lines(in recorder: StallRecorder) -> [StallLine] {
        guard let text = try? String(contentsOf: recorder.file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(StallLine.self, from: Data($0.utf8)) }
    }

    /// Blocks the calling thread, as a stuck update pass does.
    private static func holdMainThread(for duration: Duration) {
        let clock = SuspendingClock()
        let start = clock.now
        while start.duration(to: clock.now) < duration { Thread.sleep(forTimeInterval: 0.05) }
    }

    @Test func aMainThreadHeldSixSecondsWritesItsStateAndItsRecovery() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = StallRecorder(directory: directory)
        recorder.noteDestination(.agent(AgentRef(serverId: "host-1", agentId: "agent-1")))
        // The mounted items hold one expanded group: an edit of 12 lines and an unknown tool with 3 input fields.
        let edit = TimelineRow(id: "edit", turnId: nil, timestamp: nil,
                               item: .toolCall(callId: "edit", name: "edit", status: "completed",
                                               detail: .edit(filePath: "A.swift", oldString: nil, newString: nil,
                                                             unifiedDiff: (0..<12).map { "+line \($0)" }.joined(separator: "\n")),
                                               error: nil, agentMessage: nil),
                               isStreaming: false, isPending: false)
        let custom = TimelineRow(id: "custom", turnId: nil, timestamp: nil,
                                 item: .toolCall(callId: "custom", name: "custom", status: "completed",
                                                 detail: .unknown(["input": ["a": "1", "b": "2", "c": "3"]]),
                                                 error: nil, agentMessage: nil),
                                 isStreaming: false, isPending: false)
        let tools = ToolPreviewWindow(items: [.group(id: "g-edit", rows: [edit, custom])], expanded: [:],
                                      fullDetail: true, autoExpandReasoning: true)
        recorder.noteTimeline(session: "agent-1", displayItems: 420, mountedRange: 180..<420, followingBottom: true,
                              tools: tools)
        recorder.count(.viewportHeight, 500)
        recorder.start()
        defer { recorder.stop() }

        // Start just after a healthy heartbeat so the age of the last action and the
        // heartbeat gap start close together. The healthy beats also reset the prior counts.
        let heartbeatDeadline = SuspendingClock.now + .seconds(4)
        while recorder.heartbeats < 2, SuspendingClock.now < heartbeatDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(recorder.heartbeats >= 2)

        // Hold the main thread for six seconds, with counted writes inside the hold.
        recorder.count(.viewportHeight, 600)
        recorder.count(.viewportHeight, 640)
        recorder.count(.viewportHeight, 600)
        for _ in 0..<3 { recorder.count(.timelineRevision) }
        for _ in 0..<4 { recorder.count(.scrollPosition) }
        for _ in 0..<5 { recorder.count(.rowAppeared) }
        for _ in 0..<2 { recorder.count(.rowDisappeared) }
        for _ in 0..<7 { recorder.count(.rowFrame) }
        recorder.count(.olderPage)
        for _ in 0..<6 { recorder.count(.linkHoverTask) }
        recorder.selection(true)
        recorder.programmaticScroll()
        recorder.programmaticScroll()
        for _ in 0..<9 { recorder.composerMeasurement() }
        Self.holdMainThread(for: .seconds(6))

        // The recovery is written at the background thread's next tick.
        var written: [StallLine] = []
        for _ in 0..<50 where !written.contains(where: { $0.kind == .recovered }) {
            try await Task.sleep(for: .milliseconds(100))
            written = Self.lines(in: recorder)
        }
        print("STALLRECORDER lines\n" + ((try? String(contentsOf: recorder.file, encoding: .utf8)) ?? ""))

        let expected = StallCounts(viewportHeightWrites: 3, timelineRevisions: 3, programmaticScrolls: 2,
                                   scrollPositionChanges: 4, selectionPreferenceChanges: 1, rowsAppeared: 5,
                                   rowsDisappeared: 2, rowFrameReports: 7, olderPagesLoaded: 1,
                                   linkHoverTaskReplacements: 6)
        let stalls = written.filter { $0.kind == .stall }
        #expect(stalls.count == 1)
        let stall = try #require(stalls.first)
        #expect(stall.seconds >= 5 && stall.seconds < 6)
        #expect(stall.counts == expected)
        #expect(stall.viewportHeights == [500, 600, 640, 600])
        #expect(stall.page == "agent")
        #expect(stall.host == "host-1")
        #expect(stall.session == "agent-1")
        #expect(stall.timelineSession == "agent-1")
        #expect(stall.displayItems == 420)
        #expect(stall.mountedFirstDisplayIndex == 180)
        #expect(stall.mountedLastDisplayIndex == 419)
        #expect(stall.longestExpandedToolGroup == 2)
        #expect(stall.diffLinesOffered == 12)
        #expect(stall.toolInputFieldsOffered == 3)
        #expect(stall.composerMeasurements == 9)
        #expect(stall.followingBottom == true)
        #expect(stall.textSelected)
        #expect(stall.lastAction == .programmaticScroll)
        #expect((stall.lastActionAgeSeconds ?? 0) >= 4.5)
        #expect((stall.footprintMB ?? 0) > 0)
        #expect(!stall.wallTime.isEmpty)
        #expect(stall.build != nil)

        let recovery = try #require(written.last)
        #expect(recovery.kind == .recovered)
        #expect(recovery.mainThreadStack == nil)
        #expect(recovery.seconds >= 6 && recovery.seconds < 8)
        #expect(recovery.counts == expected)
        #expect(recovery.composerMeasurements == 9)

        // The heartbeat after the stall started the counts again.
        try await Task.sleep(for: .seconds(1.5))
        #expect(Self.lines(in: recorder).count == written.count)
    }

    @Test func tenHealthySecondsWriteNothing() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = StallRecorder(directory: directory)
        recorder.start()
        defer { recorder.stop() }
        for _ in 0..<100 {
            recorder.count(.rowFrame)
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(recorder.heartbeats >= 7)
        #expect(!FileManager.default.fileExists(atPath: recorder.file.path))
    }

    @Test func theFileKeepsItsLast200Lines() throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "stalls.jsonl")
        for i in 0..<240 { try StallRecorder.append(["line \(i)"], to: file, keeping: 200) }
        try StallRecorder.append(["line 240", "line 241"], to: file, keeping: 200)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 200)
        #expect(lines.first == "line 42")
        #expect(lines.last == "line 241")
    }

    @Test func theStackScheduleEndsAtFiveMinutes() {
        let reportSeconds = StallRecorder.reportSchedule().map { $0 / .seconds(1) }
        #expect(reportSeconds == [5, 10, 15, 20, 30, 60, 90, 120, 150, 180, 210, 240, 270, 300])
    }

    @Test(arguments: [true, false]) func cpuTimeDistinguishesSpinningFromSleeping(spinning: Bool) async throws {
        let directory = Self.temporaryDirectory()
        let recorder = StallRecorder(directory: directory, tick: .milliseconds(10),
                                     heartbeatInterval: .milliseconds(50),
                                     reportTimes: [.seconds(1), .milliseconds(1500)])
        recorder.start()
        defer {
            recorder.stop()
            try? FileManager.default.removeItem(at: directory)
        }

        // Let the watchdog observe a healthy heartbeat before occupying the main thread.
        try await Task.sleep(for: .milliseconds(200))
        try #require(recorder.heartbeats > 0)
        if spinning {
            let end = SuspendingClock.now + .milliseconds(1800)
            while SuspendingClock.now < end {}
        } else {
            Self.holdMainThread(for: .milliseconds(1800))
        }

        var written = Self.lines(in: recorder)
        for _ in 0..<50 where written.last?.kind != .recovered {
            try await Task.sleep(for: .milliseconds(20))
            written = Self.lines(in: recorder)
        }
        try #require(written.map(\.kind) == [.stall, .stall, .recovered])
        let serial = try #require(written.first?.stallSerial)
        for line in written {
            let wall = try #require(line.wallMilliseconds)
            let cpu = try #require(line.mainThreadCPUMilliseconds)
            #expect(line.stallSerial == serial)
            #expect(line.mountedFirstDisplayIndex == nil)
            #expect(line.mountedLastDisplayIndex == nil)
            #expect(line.longestExpandedToolGroup == nil)
            #expect(abs(line.seconds * 1_000 - Double(wall)) <= 51)
            print("STALLCPU spinning=\(spinning) kind=\(line.kind) wall=\(wall) cpu=\(cpu)")
            if spinning {
                #expect(Double(cpu) / Double(wall) >= 0.75)
                #expect(Double(cpu) / Double(wall) <= 1.05)
            } else {
                #expect(Double(cpu) / Double(wall) <= 0.15)
            }
        }
        #expect(written[1].wallMilliseconds ?? 0 >= 1_500)
    }

    @Test func aLineFromBeforeStackSamplingStillDecodes() throws {
        let data = Data("""
        {"kind":"stall","seconds":5.2,"wallTime":"2026-01-01T00:00:00Z","textSelected":false,
         "viewportHeights":[],"counts":{"viewportHeightWrites":0,"timelineRevisions":0,"programmaticScrolls":0,
         "scrollPositionChanges":0,"selectionPreferenceChanges":0,"rowsAppeared":0,"rowsDisappeared":0,
         "rowFrameReports":0,"olderPagesLoaded":0,"linkHoverTaskReplacements":0}}
        """.utf8)
        let line = try JSONDecoder().decode(StallLine.self, from: data)
        #expect(line.kind == .stall)
        #expect(line.seconds == 5.2)
        #expect(line.mainThreadStack == nil)
        #expect(line.stallSerial == nil)
        #expect(line.wallMilliseconds == nil)
        #expect(line.mainThreadCPUMilliseconds == nil)
        #expect(line.mountedFirstDisplayIndex == nil)
        #expect(line.mountedLastDisplayIndex == nil)
    }

    #if arch(arm64)
    @inline(never)
    private static func holdMainThreadUntilStallIsWritten(_ file: URL) throws -> String {
        let deadline = SuspendingClock.now + .seconds(5)
        while SuspendingClock.now < deadline {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               let line = text.split(separator: "\n").first {
                return String(line)
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        throw CocoaError(.fileReadUnknown)
    }

    @Test func aStallSamplesTheMainThreadBeforeItReturns() throws {
        let directory = Self.temporaryDirectory()
        let recorder = StallRecorder(directory: directory, tick: .milliseconds(10),
                                     heartbeatInterval: .milliseconds(20), reportTimes: [.milliseconds(100)])
        defer {
            recorder.stop()
            try? FileManager.default.removeItem(at: directory)
        }
        recorder.start()

        let raw = try Self.holdMainThreadUntilStallIsWritten(recorder.file)
        let data = Data(raw.utf8)
        let line = try JSONDecoder().decode(StallLine.self, from: data)
        #expect(line.kind == .stall)
        #expect(recorder.heartbeats == 0)
        let stack = try #require(line.mainThreadStack)
        #expect((1...64).contains(stack.frames.count))
        #expect(stack.images.allSatisfy { !$0.name.isEmpty && !$0.name.contains("/") && UUID(uuidString: $0.uuid) != nil })
        #expect(stack.frames.allSatisfy { ($0.imageIndex == -1 || stack.images.indices.contains($0.imageIndex)) && $0.offset > 0 })
        let testImage = try #require(Bundle(for: TestImage.self).executableURL?.lastPathComponent)
        #expect(stack.frames.contains { $0.imageIndex >= 0 && stack.images[$0.imageIndex].name == testImage })
        print("STALLSTACK \(raw)")
    }

    private final class TestImage: NSObject {}

    @Test func theFrameWalkerRejectsAnInvalidChain() {
        let chain = UnsafeMutableRawPointer.allocate(byteCount: 32, alignment: 16)
        defer { chain.deallocate() }
        let bottom = UInt(bitPattern: chain)
        let top = bottom + 32
        let swiftAsyncFrame = UInt(1) << 60
        var addresses = Array(repeating: UInt(0), count: Int(stall_max_frames))

        // Two records, each with a previous frame pointer and a return address.
        chain.storeBytes(of: (bottom + 16) | swiftAsyncFrame, as: UInt.self)
        chain.storeBytes(of: UInt(0x1000), toByteOffset: 8, as: UInt.self)
        chain.storeBytes(of: UInt(0), toByteOffset: 16, as: UInt.self)
        chain.storeBytes(of: UInt(0x2000), toByteOffset: 24, as: UInt.self)
        #expect(stall_walk_frames(bottom, top, bottom, &addresses, 0) == 2)
        #expect(Array(addresses.prefix(2)) == [0x1000, 0x2000])

        for invalid in [bottom - 16, bottom + 4, bottom | swiftAsyncFrame, top] {
            chain.storeBytes(of: invalid, as: UInt.self)
            #expect(stall_walk_frames(bottom, top, bottom, &addresses, 0) == 0)
        }
    }
    #endif
}
