import Foundation

// The seat readout `seat.state.v1`: each Strength Architect seat's bound plans in order, the jobs whose results
// are not yet in those plans, and its open and settled runs. The helper (`build/worker seat state --all --json`)
// writes it and the `sa-inbox` plugin's `seat_state` returns it unchanged. The client decodes only the fields it
// shows; the readout's dispatch counts, commits and heading warnings are left unread.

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

/// How many of a plan's rows are in each state. The helper reads a row's state from its runs' records, with the
/// row's Status cell as the fallback; a row built in pieces is counted through its pieces.
public struct SeatProgressCounts: Sendable, Equatable {
    public var onMain: Int
    public var atGate: Int
    /// Done and reviewed, not yet on the main branch. A readout that predates the count reads as 0.
    public var built: Int
    /// Being worked on now.
    public var running: Int
    public var notStarted: Int

    public init(onMain: Int = 0, atGate: Int = 0, built: Int = 0, running: Int = 0, notStarted: Int = 0) {
        self.onMain = onMain
        self.atGate = atGate
        self.built = built
        self.running = running
        self.notStarted = notStarted
    }

    /// Any object reads; a count it lacks reads as 0.
    init?(_ v: JSONValue?) {
        guard let v, v.objectValue != nil else { return nil }
        onMain = wholeCount(v["onMain"])
        atGate = wholeCount(v["atGate"])
        built = wholeCount(v["built"])
        running = wholeCount(v["running"])
        notStarted = wholeCount(v["notStarted"])
    }

    public var total: Int { onMain + atGate + built + running + notStarted }

    public static func + (a: SeatProgressCounts, b: SeatProgressCounts) -> SeatProgressCounts {
        SeatProgressCounts(onMain: a.onMain + b.onMain, atGate: a.atGate + b.atGate, built: a.built + b.built,
                           running: a.running + b.running, notStarted: a.notStarted + b.notStarted)
    }
}

/// A row built in pieces (`<row>.<n>` rows in the same file), with its pieces' counts.
public struct SeatRowProgress: Sendable, Equatable {
    public let row: String
    public let pieces: SeatProgressCounts

    public init(row: String, pieces: SeatProgressCounts) {
        self.row = row
        self.pieces = pieces
    }

    /// The counts sit under `pieces`; counts beside `row` are read when `pieces` is missing.
    init?(_ v: JSONValue) {
        guard let row = v["row"]?.stringValue, let pieces = SeatProgressCounts(v["pieces"]) ?? SeatProgressCounts(v) else { return nil }
        self.row = row
        self.pieces = pieces
    }
}

/// One plan file's rows by state.
public struct SeatFileProgress: Sendable, Equatable {
    /// Relative to the repository that holds the plan: "docs/plans/engine-command-calls/step5-reply-runbook.md".
    public let file: String
    public let counts: SeatProgressCounts
    /// Its rows built in pieces. Empty when it has none or the readout lacks the list.
    public let rows: [SeatRowProgress]
    /// Row IDs whose work is on main by the run records while the row's Status cell does not say so. Empty when
    /// there are none or the readout lacks the list.
    public let onMainUnmarked: [String]

    public init(file: String, counts: SeatProgressCounts, rows: [SeatRowProgress] = [], onMainUnmarked: [String] = []) {
        self.file = file
        self.counts = counts
        self.rows = rows
        self.onMainUnmarked = onMainUnmarked
    }

    init?(_ v: JSONValue) {
        guard let file = v["file"]?.stringValue, let counts = SeatProgressCounts(v) else { return nil }
        self.file = file
        self.counts = counts
        rows = (v["rows"]?.arrayValue ?? []).compactMap(SeatRowProgress.init)
        onMainUnmarked = (v["onMainUnmarked"]?.arrayValue ?? []).compactMap(\.stringValue)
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
    /// Each plan file that has rows, in the readout's order. Nil when the readout predates the field.
    public let progress: [SeatFileProgress]?
    /// The whole plan with each row counted once. Nil when the readout predates the field.
    public let progressTotal: SeatProgressCounts?

    public init(root: String, kind: Kind, staleRows: [SeatStaleRow]? = nil, progress: [SeatFileProgress]? = nil,
                progressTotal: SeatProgressCounts? = nil) {
        self.root = root
        self.kind = kind
        self.staleRows = staleRows
        self.progress = progress
        self.progressTotal = progressTotal
    }

    init?(_ v: JSONValue) {
        guard let root = v["root"]?.stringValue else { return nil }
        self.root = root
        kind = v["kind"]?.stringValue == Kind.file.rawValue ? .file : .directory
        staleRows = v["staleRows"]?.arrayValue.map { $0.compactMap(SeatStaleRow.init) }
        progress = v["progress"]?.arrayValue.map { $0.compactMap(SeatFileProgress.init) }
        progressTotal = SeatProgressCounts(v["progressTotal"])
    }
}

/// One of the seat's runs: an open one (no result yet) or one settled in the last 24 hours. It is the join
/// that names a worker the daemon lists, whose session title is only `sa-worker:<attempt id>`. Every field but
/// the agent id may be missing from an older readout.
public struct SeatRun: Sendable, Equatable {
    public let attemptId: String?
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

    public init(agentId: String, attemptId: String? = nil, runDirectory: String = "", plan: String = "", row: String = "", name: String? = nil,
                outcome: String? = nil, job: String? = nil, startedAt: Date? = nil, status: String? = nil,
                completedAt: Date? = nil) {
        self.agentId = agentId
        self.attemptId = attemptId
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
        attemptId = nonEmpty(v["attemptId"])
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
    public var id: String { assignmentId ?? seat }
    public let assignmentId: String?
    public let assignmentState: String?
    public let assignmentRole: String?
    public let hasHolder: Bool
    public let pendingAnswers: Int
    public let blockedRows: Int
    public let heldRows: Int
    public let generation: Int?
    public let provider: String?
    public let model: String?
    public let thinking: String?
    /// The seat's name, e.g. "Engine".
    public let seat: String
    /// The seat's current Paseo session, from the seat table.
    public let agentId: String?
    /// The coordinator's session id, when the seat has a separate coordinator.
    public let coordinatorAgentId: String?
    /// The bound roots in the seat's order.
    public let plans: [SeatPlan]
    public let openRuns: [SeatRun]
    /// Runs that settled in the last 24 hours.
    public let settledRuns24h: [SeatRun]

    init?(_ v: JSONValue) {
        guard let seat = v["seat"]?.stringValue, !seat.isEmpty else { return nil }
        self.seat = seat
        assignmentId = nonEmpty(v["assignmentId"])
        pendingAnswers = v["owedAnswers"]?.arrayValue?.count ?? 0
        let roots = v["plans"]?.arrayValue ?? []
        blockedRows = roots.reduce(0) { $0 + wholeCount($1["blocked"]) }
        heldRows = roots.reduce(0) { $0 + wholeCount($1["held"]) }
        assignmentState = nonEmpty(v["assignmentState"])
        assignmentRole = nonEmpty(v["assignmentRole"])
        hasHolder = v["hasHolder"]?.boolValue == true || nonEmpty(v["agentId"]) != nil
        generation = v["generation"]?.doubleValue.flatMap { Int(exactly: $0) }
        provider = nonEmpty(v["provider"])
        model = nonEmpty(v["model"])
        thinking = nonEmpty(v["thinking"])
        agentId = v["agentId"]?.stringValue
        coordinatorAgentId = nonEmpty(v["coordinator"]?["agentId"])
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

/// A whole non-negative count; anything else reads as 0.
private func wholeCount(_ v: JSONValue?) -> Int {
    guard let n = v?.doubleValue, n.isFinite, n >= 0 else { return 0 }
    return Int(n)
}

/// A string with text in it; empty or missing reads as nil.
private func nonEmpty(_ v: JSONValue?) -> String? {
    guard let s = v?.stringValue, !s.isEmpty else { return nil }
    return s
}
