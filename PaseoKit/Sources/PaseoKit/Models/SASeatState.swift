import Foundation

// The seat readout `seat.state.v1`: each Strength Architect seat's bound plans in order, the jobs whose results
// are not yet in those plans, and its open and settled runs. The helper (`build/worker seat state --all --json`)
// writes it and the `sa-inbox` plugin's `seat_state` returns it unchanged. The client decodes only the fields it
// shows; the readout's counts, commits and heading warnings are left unread.

public enum SeatStateSchema {
    public static let v1 = "seat.state.v1"
}

/// A job that returned without its result written into the plan: its row's line in the bound plan file has not
/// changed since the job came back.
public struct SeatStaleRow: Sendable, Equatable {
    public let runDirectory: String
    /// The plan file the row lives in, relative to the workspace root.
    public let plan: String
    /// The row's ID, e.g. "D2".
    public let row: String
    public let returnedAt: Date?

    public init(runDirectory: String, plan: String, row: String, returnedAt: Date?) {
        self.runDirectory = runDirectory
        self.plan = plan
        self.row = row
        self.returnedAt = returnedAt
    }

    init?(_ v: JSONValue) {
        guard let runDirectory = v["runDirectory"]?.stringValue else { return nil }
        self.runDirectory = runDirectory
        plan = v["plan"]?.stringValue ?? ""
        row = v["row"]?.stringValue ?? ""
        returnedAt = v["returnedAt"]?.dateValue
    }
}

/// A bound plan root: a plan file or a plan directory.
public struct SeatPlan: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable { case file, directory }

    public var id: String { root }
    /// The plan file or plan directory, relative to the workspace root.
    public let root: String
    public let kind: Kind
    /// Jobs that returned without their result in the plan. Nil when the readout predates the field; a helper
    /// that has it sends an empty list for a plan with none.
    public let staleRows: [SeatStaleRow]?

    public init(root: String, kind: Kind, staleRows: [SeatStaleRow]? = nil) {
        self.root = root
        self.kind = kind
        self.staleRows = staleRows
    }

    init?(_ v: JSONValue) {
        guard let root = v["root"]?.stringValue else { return nil }
        self.root = root
        kind = v["kind"]?.stringValue == Kind.file.rawValue ? .file : .directory
        staleRows = v["staleRows"]?.arrayValue.map { $0.compactMap(SeatStaleRow.init) }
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
    /// The bound roots in the seat's order.
    public let plans: [SeatPlan]
    public let openRuns: [SeatRun]
    /// Runs that settled in the last 24 hours.
    public let settledRuns24h: [SeatRun]

    init?(_ v: JSONValue) {
        guard let seat = v["seat"]?.stringValue, !seat.isEmpty else { return nil }
        self.seat = seat
        agentId = v["agentId"]?.stringValue
        plans = (v["plans"]?.arrayValue ?? []).compactMap(SeatPlan.init)
        openRuns = (v["openRuns"]?.arrayValue ?? []).compactMap(SeatRun.init)
        settledRuns24h = (v["settledRuns24h"]?.arrayValue ?? []).compactMap(SeatRun.init)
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
