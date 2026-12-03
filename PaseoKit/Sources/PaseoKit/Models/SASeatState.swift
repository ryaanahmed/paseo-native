import Foundation

// The seat readout `seat.state.v1`: each Strength Architect seat's bound plans in order, the counts from its
// dispatch trail, its open runs and its heading warnings. The helper (`build/worker seat state --all --json`)
// writes it and the `sa-inbox` plugin's `seat_state` returns it unchanged. Counts only; nothing here is read out
// of a plan.

public enum SeatStateSchema {
    public static let v1 = "seat.state.v1"
}

/// A plan's last commit, as the helper read it from Git.
public struct SeatPlanCommit: Sendable, Equatable {
    public let sha: String
    public let at: Date?
    /// `origin/main` in the reference checkout for a product plan, `HEAD` of the workspace otherwise.
    public let ref: String

    public init(sha: String, at: Date?, ref: String) {
        self.sha = sha
        self.at = at
        self.ref = ref
    }

    init?(_ v: JSONValue) {
        guard let sha = v["sha"]?.stringValue else { return nil }
        self.sha = sha
        at = v["at"]?.dateValue
        ref = v["ref"]?.stringValue ?? ""
    }
}

/// One of a plan's most dispatched rows in the last 72 hours, by the `Plan:` line its dispatches recorded.
public struct SeatRowCount: Sendable, Equatable {
    public let plan: String
    public let row: String
    public let dispatches: Int

    public init(plan: String, row: String, dispatches: Int) {
        self.plan = plan
        self.row = row
        self.dispatches = dispatches
    }
}

/// Dispatches in the last 24 hours on a plan the seat has not bound.
public struct SeatPlanCount: Sendable, Equatable {
    public let plan: String
    public let dispatches: Int

    public init(plan: String, dispatches: Int) {
        self.plan = plan
        self.dispatches = dispatches
    }
}

/// A bound plan root and its counts from the dispatch trail.
public struct SeatPlan: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable { case file, directory }

    public var id: String { root }
    /// The plan file or plan directory, relative to the workspace root.
    public let root: String
    public let kind: Kind
    /// The file the seat's brief sends for this root; nil when nothing is sent.
    public let briefFile: String?
    /// Why nothing is sent ("no STATUS.md", "216368 bytes, not sent"); empty otherwise.
    public let briefNote: String
    public let dispatches24h: Int
    public let lastDispatchAt: Date?
    public let lastCommit: SeatPlanCommit?
    public let returnsSinceLastCommit: Int
    public let topRows72h: [SeatRowCount]

    init?(_ v: JSONValue) {
        guard let root = v["root"]?.stringValue else { return nil }
        self.root = root
        kind = v["kind"]?.stringValue == Kind.file.rawValue ? .file : .directory
        briefFile = v["briefFile"]?.stringValue
        briefNote = v["briefNote"]?.stringValue ?? ""
        dispatches24h = seatCount(v["dispatches24h"])
        lastDispatchAt = v["lastDispatchAt"]?.dateValue
        lastCommit = v["lastCommit"].flatMap(SeatPlanCommit.init)
        returnsSinceLastCommit = seatCount(v["returnsSinceLastCommit"])
        topRows72h = (v["topRows72h"]?.arrayValue ?? []).compactMap { r in
            guard let plan = r["plan"]?.stringValue else { return nil }
            return SeatRowCount(plan: plan, row: r["row"]?.stringValue ?? "", dispatches: seatCount(r["dispatches"]))
        }
    }

    /// The file a click opens: the brief's file, or the root itself when it is a file and nothing is sent for it.
    public var openPath: String? {
        if let briefFile, !briefFile.isEmpty { return briefFile }
        return kind == .file ? root : nil
    }
}

/// One of the seat's runs: an open one (no result yet) or one settled in the last 24 hours. It is the join
/// that names a worker the daemon lists, whose session title is only `sa-worker:<attempt id>`. Every field but
/// the agent id may be missing from an older readout.
public struct SeatRun: Sendable, Equatable {
    public let agentId: String
    public let runDirectory: String
    /// The plan path and row its dispatch recorded.
    public let plan: String
    public let row: String
    /// The run's name, e.g. "cc-d2-readers-accessory-finish-04".
    public let name: String?
    /// One sentence saying what the worker was asked for.
    public let outcome: String?
    public let job: String?
    public let startedAt: Date?
    /// Settled runs only.
    public let status: String?
    public let completedAt: Date?

    public init(agentId: String, runDirectory: String = "", plan: String = "", row: String = "", name: String? = nil,
                outcome: String? = nil, job: String? = nil, startedAt: Date? = nil, status: String? = nil,
                completedAt: Date? = nil) {
        self.agentId = agentId
        self.runDirectory = runDirectory
        self.plan = plan
        self.row = row
        self.name = name
        self.outcome = outcome
        self.job = job
        self.startedAt = startedAt
        self.status = status
        self.completedAt = completedAt
    }

    init?(_ v: JSONValue) {
        guard let agentId = v["agentId"]?.stringValue, !agentId.isEmpty else { return nil }
        self.agentId = agentId
        runDirectory = v["runDirectory"]?.stringValue ?? ""
        plan = v["plan"]?.stringValue ?? ""
        row = v["row"]?.stringValue ?? ""
        name = nonEmpty(v["name"])
        outcome = nonEmpty(v["outcome"])
        job = nonEmpty(v["job"])
        startedAt = v["startedAt"]?.dateValue
        status = nonEmpty(v["status"])
        completedAt = v["completedAt"]?.dateValue
    }
}

/// One seat in the readout.
public struct SeatRecord: Sendable, Equatable, Identifiable {
    public var id: String { seat }
    /// The seat's name, e.g. "Engine".
    public let seat: String
    /// The seat's current Paseo session, from the seat table.
    public let agentId: String?
    public let charter: String
    public let board: String
    /// The bound roots in the seat's order.
    public let plans: [SeatPlan]
    public let unboundDispatches24h: [SeatPlanCount]
    public let openRuns: [SeatRun]
    /// Runs that settled in the last 24 hours.
    public let settledRuns24h: [SeatRun]
    /// One line per charter or board heading out of shape.
    public let headingWarnings: [String]

    init?(_ v: JSONValue) {
        guard let seat = v["seat"]?.stringValue, !seat.isEmpty else { return nil }
        self.seat = seat
        agentId = v["agentId"]?.stringValue
        charter = v["charter"]?.stringValue ?? ""
        board = v["board"]?.stringValue ?? ""
        plans = (v["plans"]?.arrayValue ?? []).compactMap(SeatPlan.init)
        unboundDispatches24h = (v["unboundDispatches24h"]?.arrayValue ?? []).compactMap { u in
            guard let plan = u["plan"]?.stringValue else { return nil }
            return SeatPlanCount(plan: plan, dispatches: seatCount(u["dispatches"]))
        }
        openRuns = (v["openRuns"]?.arrayValue ?? []).compactMap(SeatRun.init)
        settledRuns24h = (v["settledRuns24h"]?.arrayValue ?? []).compactMap(SeatRun.init)
        headingWarnings = (v["headingWarnings"]?.arrayValue ?? []).compactMap(\.stringValue)
    }
}

/// The whole readout. Any schema but `seat.state.v1`, or no `seats` array, is refused.
public struct SeatState: Sendable, Equatable {
    public let generatedAt: Date?
    public let seats: [SeatRecord]

    public init?(_ v: JSONValue) {
        guard v["schema"]?.stringValue == SeatStateSchema.v1, let rows = v["seats"]?.arrayValue else { return nil }
        generatedAt = v["generatedAt"]?.dateValue
        seats = rows.compactMap(SeatRecord.init)
    }
}

/// What `seat_health` returns when it has started the read: `{ "started": true, "log": "<path>" }`. The plugin
/// starts the helper detached, so it knows the log it writes the helper's output to, not the run directory the
/// helper creates; a `runDirectory` is still read when an answer carries one.
public struct SeatHealthStart: Sendable, Equatable {
    /// The helper's output, an absolute path on the plugin's host.
    public let log: String?
    public let runDirectory: String?

    public init(log: String?, runDirectory: String? = nil) {
        self.log = log
        self.runDirectory = runDirectory
    }

    init?(_ v: JSONValue) {
        guard v["started"]?.boolValue == true else { return nil }
        log = v["log"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        runDirectory = v["runDirectory"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// A string with text in it; empty or missing reads as nil.
private func nonEmpty(_ v: JSONValue?) -> String? {
    guard let s = v?.stringValue, !s.isEmpty else { return nil }
    return s
}

/// A whole, non-negative count; anything else reads as 0.
private func seatCount(_ v: JSONValue?) -> Int {
    guard let n = v?.doubleValue, let i = Int(exactly: n), i >= 0 else { return 0 }
    return i
}
