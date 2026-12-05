import Darwin
import os

/// The most recent session open. The recorder can read it while the main queue is blocked.
public enum SessionOpenPhases {
    enum Phase: String, Sendable {
        case click, request, decode, reduce, publish, display, geometry
    }

    enum Kind: String, Sendable {
        case coldTail, afterCursor, full
    }

    public struct Display: Equatable, Sendable {
        fileprivate var open: Int
        fileprivate var request: Int?
    }

    public struct Request: Sendable {
        fileprivate var number: Int
    }

    fileprivate struct Open: Sendable {
        var number: Int
        var host: String
        var agent: String
        var click: SuspendingClock.Instant
        var clickMB: Int?
        var request: Int?
        var kind: Kind?
        var bytes = 0
        var entries = 0
        var pages = 0
        var decodeTime: Duration = .zero
        var requestAt: Int?
        var decodeAt: Int?
        var reduceAt: Int?
        var publishAt: Int?
        var displayAt: Int?
        var geometryAt: Int?
        var publishMB: Int?
        var publishedRevision: Int?
        var phase = Phase.click
        var marks = 1

        func elapsed(at now: SuspendingClock.Instant) -> Int {
            Int(click.duration(to: now) / .milliseconds(1))
        }

        mutating func mark(_ phase: Phase) {
            self.phase = phase
            marks += 1
        }
    }

    private struct State: Sendable {
        var sequence = 0
        var open: Open?
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    public static func begin(host: String, agent: String, at click: SuspendingClock.Instant, footprintMB: Int?) {
        state.withLock {
            $0.sequence += 1
            $0.open = Open(number: $0.sequence, host: host, agent: agent, click: click, clickMB: footprintMB)
        }
    }

    public static func retarget(host: String, agent: String?) {
        state.withLock {
            if let agent, $0.open?.host == host { $0.open?.agent = agent }
            else { $0.open = nil }
        }
    }

    public static func requestFullHistory(host: String, agent: String) -> Request? {
        request(host: host, agent: agent, kind: .full)
    }

    static func request(host: String, agent: String, kind: Kind) -> Request? {
        state.withLock {
            guard $0.open?.host == host, $0.open?.agent == agent else { return nil }
            // A reopened frozen window can fetch its full snapshot alongside live catch-up.
            // Keep the request for the content being opened if both use the same session.
            if kind != .full, $0.open?.kind == .full || $0.open?.publishAt != nil { return nil }
            $0.sequence += 1
            let number = $0.sequence
            $0.open?.request = number
            $0.open?.kind = kind
            let elapsed = $0.open?.elapsed(at: .now)
            $0.open?.requestAt = elapsed
            $0.open?.bytes = 0
            $0.open?.entries = 0
            $0.open?.pages = 0
            $0.open?.decodeAt = nil
            $0.open?.decodeTime = .zero
            $0.open?.reduceAt = nil
            $0.open?.publishAt = nil
            $0.open?.publishMB = nil
            $0.open?.publishedRevision = nil
            $0.open?.mark(.request)
            return Request(number: number)
        }
    }

    static func decoded(_ request: Request, bytes: Int, entries: Int, duration: Duration) {
        state.withLock {
            guard $0.open?.request == request.number else { return }
            $0.open?.bytes += bytes
            $0.open?.entries += entries
            $0.open?.pages += 1
            $0.open?.decodeTime += duration
            let elapsed = $0.open?.elapsed(at: .now)
            $0.open?.decodeAt = elapsed
            $0.open?.mark(.decode)
        }
    }

    static func reduced(_ request: Request) {
        state.withLock {
            guard $0.open?.request == request.number else { return }
            let elapsed = $0.open?.elapsed(at: .now)
            $0.open?.reduceAt = elapsed
            $0.open?.mark(.reduce)
        }
    }

    public static func published(_ request: Request, revision: Int) {
        let footprint = footprintMB()
        state.withLock {
            guard $0.open?.request == request.number else { return }
            let elapsed = $0.open?.elapsed(at: .now)
            $0.open?.publishAt = elapsed
            $0.open?.publishMB = footprint
            $0.open?.publishedRevision = revision
            $0.open?.displayAt = nil
            $0.open?.geometryAt = nil
            $0.open?.mark(.publish)
        }
    }

    public static func display(host: String, agent: String, revision: Int) -> Display? {
        state.withLock {
            guard let open = $0.open, open.host == host, open.agent == agent, open.geometryAt == nil,
                  revision >= (open.publishedRevision ?? 0) else { return nil }
            return Display(open: open.number, request: open.publishAt == nil ? nil : open.request)
        }
    }

    public static func displayed(_ display: Display) {
        state.withLock {
            guard let open = $0.open, matches(display, open), open.displayAt == nil else { return }
            $0.open?.displayAt = open.elapsed(at: .now)
            $0.open?.mark(.display)
        }
    }

    public static func geometry(_ display: Display) {
        state.withLock {
            guard let open = $0.open, matches(display, open), open.displayAt != nil, open.geometryAt == nil else { return }
            $0.open?.geometryAt = open.elapsed(at: .now)
            $0.open?.mark(.geometry)
        }
    }

    private static func matches(_ display: Display, _ open: Open) -> Bool {
        display.open == open.number && display.request == (open.publishAt == nil ? nil : open.request)
    }

    /// A value snapshot for a stall line. Formatting happens outside the lock.
    public struct Snapshot: Sendable {
        fileprivate var open: Open
        var phase: Phase { open.phase }
        var marks: Int { open.marks }

        public func line(at now: SuspendingClock.Instant) -> String {
            func field(_ value: Int?) -> String { value.map(String.init) ?? "-" }
            let times = [open.requestAt, open.decodeAt, open.reduceAt, open.publishAt, open.displayAt, open.geometryAt]
            let decodeMS = Int(open.decodeTime / .milliseconds(1))
            return "\(open.phase.rawValue) \(open.kind?.rawValue ?? "-") \(open.bytes)/\(open.entries)/\(open.pages) "
                + times.map(field).joined(separator: "/")
                + " \(field(open.clickMB))/\(field(open.publishMB)) \(open.elapsed(at: now)) \(decodeMS)"
        }
    }

    public static func snapshot() -> Snapshot? {
        state.withLock { $0.open.map { Snapshot(open: $0) } }
    }

    /// Physical process footprint, as shown by Activity Monitor.
    private static func footprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    public static func footprintMB() -> Int? {
        footprintBytes().map { Int($0 / 1_048_576) }
    }
}
