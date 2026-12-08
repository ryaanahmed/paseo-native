import Darwin
import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// What a long open session costs to hold and to extend, at 30,000 and 100,000 rows: the memory of
/// its rows, the stream batch's copy of them, the reducer's tool lookups, and the display-item update
/// per appended row, after a tool call in an earlier turn, after a catch-up page and after an older page.
/// Each size prints a `SCALE` line with times for reading; the expectations are on counted work
/// (rows read by the lookups, display rows walked per append), so a busy Mac cannot fail them.
@Suite(.serialized) @MainActor struct TimelineScaleTests {
    /// The process's physical footprint, after returning freed pages to the system.
    private static func footprint() -> Int {
        malloc_zone_pressure_relief(nil, 0)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    private static func milliseconds(_ duration: Duration) -> String {
        String(format: "%.3f", Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1e3)
    }

    private func entry(_ seq: Int, _ item: JSONValue) -> JSONValue {
        ["epoch": "fixture", "seq": .number(Double(seq)), "event": ["type": "timeline", "item": item]]
    }

    @Test(arguments: [6_000, 20_000]) func longSessionCost(turns: Int) {
        let clock = ContinuousClock()
        let before = Self.footprint()
        var built: AgentTimeline!
        let buildTime = clock.measure { built = longMixedSession(turns: turns) }
        var timeline = built!
        let held = Self.footprint() - before
        // What the rows hold, estimated from their structs and the text of their items.
        let estimate = timeline.rows.reduce(0) { $0 + MemoryLayout<TimelineRow>.stride + String(describing: $1.item).utf8.count }
        var seq = timeline.rows.count
        let rows = timeline.rows.count

        // The stream batch reduces a copy while the store keeps its own, so its first write copies the row array.
        var batchCopy = Duration.zero
        for i in 0..<20 {
            let kept = timeline
            batchCopy += clock.measure {
                _ = timeline.applyStream(entry(seq, ["type": "assistant_message", "text": .string("chunk \(i)")]))
            }
            seq += 1
            _ = kept.rows.count
        }
        // The same chunks reduced into a timeline nothing else holds.
        var inPlace = Duration.zero
        for i in 0..<20 {
            inPlace += clock.measure {
                _ = timeline.applyStream(entry(seq, ["type": "assistant_message", "text": .string("chunk \(i)")]))
            }
            seq += 1
        }

        // A recent tool call's update is found from the tail; a new call reads every row to learn it is new.
        _ = timeline.applyStream(entry(seq, ["type": "tool_call", "callId": "recent", "name": "shell", "status": "running",
                                             "detail": ["type": "shell", "command": "make"]]))
        seq += 1
        var update = Duration.zero, newCall = Duration.zero
        let updateRead = AgentTimeline.RowSearchCount(), newCallRead = AgentTimeline.RowSearchCount()
        for i in 0..<20 {
            update += clock.measure {
                AgentTimeline.$rowSearchCount.withValue(updateRead) {
                    _ = timeline.applyStream(entry(seq, ["type": "tool_call", "callId": "recent", "name": "shell", "status": "running",
                                                         "detail": ["type": "shell", "command": "make", "output": .string("line \(i)")]]))
                }
            }
            seq += 1
            newCall += clock.measure {
                AgentTimeline.$rowSearchCount.withValue(newCallRead) {
                    _ = timeline.applyStream(entry(seq, ["type": "tool_call", "callId": .string("new-\(i)"), "name": "shell",
                                                         "status": "running", "detail": ["type": "shell", "command": "ls"]]))
                }
            }
            seq += 1
        }

        // Display items: a full build against the update for one appended row.
        let cache = DisplayItemCache()
        let fullBuild = clock.measure {
            _ = cache.items(timeline, lastTurnActive: true, collapse: true, separateReasoning: false)
        }
        var appendUpdate = Duration.zero
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        for i in 0..<20 {
            _ = timeline.applyStream(entry(seq, ["type": "assistant_message", "text": .string(" more \(i)")]))
            seq += 1
            appendUpdate += clock.measure {
                _ = cache.items(timeline, lastTurnActive: true, collapse: true, separateReasoning: false)
            }
        }
        TimelineScrollMetrics.active = nil

        // The changes the timeline's change record cannot place in the last turn, each counted in
        // display rows walked and row revisions compared: a tool call in turn 3 finishing, a catch-up
        // page of 200 entries (more changes than the record keeps), and an older page of 40 entries.
        func displayWork(_ change: (inout AgentTimeline) -> Void) -> (rows: Int, revisions: Int, liveRows: Int, time: Duration) {
            change(&timeline)
            let work = TimelineScrollMetrics()
            TimelineScrollMetrics.active = work
            defer { TimelineScrollMetrics.active = nil }
            let time = clock.measure { _ = cache.items(timeline, lastTurnActive: true, collapse: true, separateReasoning: false) }
            return (work.count(of: "displayRows"), work.count(of: "revisionsCompared"), timeline.rows.count, time)
        }
        let earlierTool = displayWork { timeline in
            _ = timeline.applyStream(entry(seq, ["type": "tool_call", "callId": "build-3", "name": "shell", "status": "completed",
                                                 "detail": ["type": "shell", "command": "swift build", "output": "rebuilt", "exitCode": 0]]))
        }
        seq += 1
        let catchUp = displayWork { timeline in
            let entries: [JSONValue] = (0..<200).map { i in
                let item: JSONValue = i.isMultiple(of: 2)
                    ? ["type": "tool_call", "callId": .string("catch-\(i)"), "name": "shell", "status": "completed",
                       "detail": ["type": "shell", "command": "ls"]]
                    : ["type": "assistant_message", "text": .string("caught up \(i)")]
                return ["seqStart": .number(Double(seq + i)), "seqEnd": .number(Double(seq + i)), "item": item]
            }
            timeline.applyPage(["direction": "after", "epoch": "fixture", "entries": .array(entries),
                                "endCursor": ["seq": .number(Double(seq + 199))]])
        }
        seq += 200
        let older = displayWork { timeline in
            var entries: [JSONValue] = []
            for i in 0..<10 {
                func add(_ offset: Int, _ item: JSONValue) {
                    let at = -40 + i * 4 + offset
                    entries.append(["seqStart": .number(Double(at)), "seqEnd": .number(Double(at)), "item": item])
                }
                add(0, ["type": "user_message", "messageId": .string("old-prompt-\(i)"), "text": "Earlier."])
                add(1, ["type": "reasoning", "text": "Earlier thought."])
                add(2, ["type": "tool_call", "callId": .string("old-\(i)"), "name": "shell", "status": "completed",
                        "detail": ["type": "shell", "command": "ls"]])
                add(3, ["type": "assistant_message", "text": "Earlier reply."])
            }
            timeline.applyProjectedOlderPage(["direction": "before", "epoch": "fixture", "entries": .array(entries),
                                              "startCursor": ["seq": -40], "hasOlder": true])
        }

        print("SCALE rows=\(rows) build=\(Self.milliseconds(buildTime))ms footprint=\(held / 1_048_576)MB estimate=\(estimate / 1_048_576)MB rowStride=\(MemoryLayout<TimelineRow>.stride)B "
              + "batchCopy=\(Self.milliseconds(batchCopy / 20))ms inPlace=\(Self.milliseconds(inPlace / 20))ms "
              + "toolUpdate=\(Self.milliseconds(update / 20))ms newTool=\(Self.milliseconds(newCall / 20))ms "
              + "displayFull=\(Self.milliseconds(fullBuild))ms displayAppend=\(Self.milliseconds(appendUpdate / 20))ms "
              + "displayRowsPerAppend=\(metrics.count(of: "displayRows") / 20) "
              + "toolUpdateRowsRead=\(updateRead.rows / 20) newToolRowsRead=\(newCallRead.rows / 20) "
              + "earlierToolDisplayRows=\(earlierTool.rows) earlierToolRevisions=\(earlierTool.revisions) earlierTool=\(Self.milliseconds(earlierTool.time))ms "
              + "catchUpDisplayRows=\(catchUp.rows) catchUpRevisions=\(catchUp.revisions) catchUp=\(Self.milliseconds(catchUp.time))ms "
              + "olderDisplayRows=\(older.rows) olderRevisions=\(older.revisions) older=\(Self.milliseconds(older.time))ms")

        // Counted in rows read, not time. A recent tool call's update is found from the tail: it
        // reads the rows appended after the call (1 to 21 here, 10 on average), whatever the
        // session's length. A new call still reads every row to learn it is new; that is printed,
        // not held, because the row-storage work is meant to remove it.
        #expect(updateRead.rows / 20 <= 25, "a recent tool call's update searches from the tail")
        #expect(metrics.count(of: "displayRows") / 20 <= 12)
        #expect(metrics.count(of: "revisionsCompared") == 0, "an append compares no row revisions")
        // Each change rebuilds the turns around it and compares at most one revision per live row.
        #expect(earlierTool.rows <= 40, "a tool call in an earlier turn rebuilds its own turn")
        #expect(catchUp.rows <= 600, "a catch-up page rebuilds its rows and the last turn")
        #expect(older.rows <= 600, "an older page rebuilds its rows and the first turn")
        for work in [earlierTool, catchUp, older] {
            #expect(work.revisions <= work.liveRows, "revisions compared \(work.revisions) of \(work.liveRows) rows")
        }
    }
}
