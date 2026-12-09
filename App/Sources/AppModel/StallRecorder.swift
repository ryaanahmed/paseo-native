import Foundation
import os
import PaseoKit
#if os(macOS)
import AppKit
#endif

/// Notices when the main thread stops answering and writes what the client's state was doing to
/// `~/Library/Logs/Paseo Native/stalls.jsonl` along with a sample of the main thread's stack.
///
/// A background thread asks the main queue for a heartbeat every second and checks four times a second
/// how long ago the last one came. When no heartbeat has come
/// for 5 seconds it appends one JSON line, again at 10, 15, 20 and 30 seconds, then every 30 seconds
/// through five minutes. It writes the whole length when the main thread answers. The file keeps
/// its last 200 lines.
/// Healthy running writes nothing.
///
/// The main thread keeps a breadcrumb here: the page in front, the timeline's size and follow state,
/// the tool previews its mounted items draw, the last thing the person did, and counts of the state
/// writes the hang diagnosis could not see.
/// The counts reset at each heartbeat, so a line written during a stall shows what ran inside it.
/// The background thread reads the breadcrumb under the lock, never by asking the main thread.
///
/// Started on macOS only (`PaseoApp.init`). On iOS the type compiles and its counts go nowhere.
final class StallRecorder: Sendable {
    static let shared = StallRecorder(directory: defaultDirectory, capturesSessionOpen: true)

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appending(path: "Logs", directoryHint: .isDirectory)
            .appending(path: "Paseo Native", directoryHint: .isDirectory)
    }

    /// State writes counted between heartbeats.
    enum Counter: Sendable {
        /// The session view wrote its viewport height (the column's minimum height); the value is kept.
        case viewportHeight
        /// The session view received a new timeline revision.
        case timelineRevision
        /// The scroller's bound `ScrollPosition` changed.
        case scrollPosition
        /// A row reported its first frame after mounting.
        case rowAppeared
        /// A row left the list.
        case rowDisappeared
        /// A mounted row reported its frame.
        case rowFrame
        /// An older page of the timeline arrived.
        case olderPage
        /// A link's hover handler replaced its pending open or close task.
        case linkHoverTask
    }

    /// What the person, or the timeline on their behalf, did last.
    enum Action: String, Codable, Sendable {
        case send, wheel, click, key, resize, programmaticScroll, sessionSwitch, pageSwitch
    }

    let directory: URL
    var file: URL { directory.appending(path: "stalls.jsonl") }
    /// How often the background thread wakes to check the gap since the last heartbeat.
    let tick: Duration
    /// How long after one heartbeat the next is asked for.
    let heartbeatInterval: Duration
    /// The first line of a stall.
    let firstReport: Duration
    private let reportTimes: [Duration]
    let keptLines: Int

    private let capturesSessionOpen: Bool
    private let state: OSAllocatedUnfairLock<State>
    private let clock = SuspendingClock()

    init(directory: URL, tick: Duration = .milliseconds(250), heartbeatInterval: Duration = .seconds(1),
         reportTimes: [Duration] = StallRecorder.reportSchedule(), keptLines: Int = 200, capturesSessionOpen: Bool = false) {
        self.directory = directory
        self.tick = tick
        self.heartbeatInterval = heartbeatInterval
        self.firstReport = reportTimes[0]
        self.reportTimes = reportTimes
        self.keptLines = keptLines
        self.capturesSessionOpen = capturesSessionOpen
        state = OSAllocatedUnfairLock(initialState: State(lastHeartbeat: SuspendingClock.now))
    }

    // MARK: Breadcrumb, written by the main thread

    /// One counted state write: a lock and an add.
    func count(_ counter: Counter, _ value: CGFloat? = nil) {
        state.withLock { $0.crumb.count(counter, value: value) }
    }

    #if DEBUG
    /// Read the viewport samples from tests without starting the app's shared heartbeat.
    func viewportHeightSample() -> (writes: Int, heights: [Double]) {
        state.withLock { ($0.crumb.counts.viewportHeightWrites, $0.crumb.viewportHeights) }
    }

    func timelineIsFollowingBottom() -> Bool? {
        state.withLock { $0.crumb.followingBottom }
    }

    /// Composer size requests since the last heartbeat.
    func composerMeasurementCount() -> Int {
        state.withLock { $0.crumb.composerMeasurements }
    }
    #endif

    /// SwiftUI asked the session composer for its size. Counted apart from `StallCounts` and written
    /// beside the tool preview counts, so a line says whether a hold went through the composer.
    func composerMeasurement() {
        state.withLock { $0.crumb.composerMeasurements += 1 }
    }

    /// The timeline issued a scroll: counted, and the last action.
    func programmaticScroll() {
        let now = clock.now
        state.withLock {
            $0.crumb.counts.programmaticScrolls += 1
            $0.crumb.lastAction = .programmaticScroll
            $0.crumb.lastActionAt = now
        }
    }

    func action(_ action: Action) {
        let now = clock.now
        state.withLock {
            $0.crumb.lastAction = action
            $0.crumb.lastActionAt = now
        }
    }

    /// The reply selection preference changed: counted, and whether text is selected now.
    func selection(_ selected: Bool) {
        state.withLock {
            $0.crumb.counts.selectionPreferenceChanges += 1
            $0.crumb.textSelected = selected
        }
    }

    /// The page in front changed. Moving to a session is a session switch; anything else a page switch.
    func noteDestination(_ destination: Destination?) {
        let (page, host, session): (String, String?, String?) = switch destination {
        case .agent(let ref): ("agent", ref.serverId, ref.agentId)
        case .workspace(let ref): ("workspace", ref.serverId, nil)
        case .newChat: ("newChat", nil, nil)
        case .projects: ("projects", nil, nil)
        case .history: ("history", nil, nil)
        case .schedules: ("schedules", nil, nil)
        case .usage: ("usage", nil, nil)
        case .overview: ("overview", nil, nil)
        case .inbox: ("inbox", nil, nil)
        case .seats: ("seats", nil, nil)
        case nil: ("none", nil, nil)
        }
        let action: Action = session != nil ? .sessionSwitch : .pageSwitch
        let now = clock.now
        state.withLock {
            $0.crumb.page = page
            $0.crumb.host = host
            $0.crumb.session = session
            $0.crumb.lastAction = action
            $0.crumb.lastActionAt = now
        }
    }

    /// The session view's latest display item count, mounted slice and follow flag, and its mounted
    /// items' tool previews, which are counted only when a line is written.
    func noteTimeline(session: String, displayItems: Int, mountedRange: Range<Int>, followingBottom: Bool,
                      tools: ToolPreviewWindow? = nil) {
        state.withLock {
            $0.crumb.timelineSession = session
            $0.crumb.displayItems = displayItems
            $0.crumb.mountedRange = mountedRange
            $0.crumb.followingBottom = followingBottom
            $0.crumb.tools = tools
        }
    }

    #if os(macOS)
    /// Records wheel steps, clicks, keys and window resizes as the last action. Called once, for the
    /// shared recorder, on the main thread; the monitors live as long as the app.
    @MainActor func observeUserEvents() {
        _ = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .keyDown]) { [self] event in
            switch event.type {
            case .scrollWheel: action(.wheel)
            case .leftMouseDown: action(.click)
            default: action(.key)
            }
            return event
        }
        _ = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: nil, queue: nil) { [self] _ in
            action(.resize)
        }
    }
    #endif

    // MARK: Launch

    func beginLaunch(at entry: SuspendingClock.Instant) {
        state.withLock { $0.crumb.launch = LaunchPhases(entry: entry) }
    }

    func launch(_ phase: LaunchPhases.Phase) {
        let now = clock.now
        state.withLock { $0.crumb.launch?.mark(phase, at: now) }
    }

    func keychainLoaded() {
        let now = clock.now
        state.withLock { $0.crumb.launch?.keychainLoaded(at: now) }
    }

    // MARK: Heartbeat

    /// Starts the background thread. Call once.
    func start(at now: SuspendingClock.Instant = .now) {
        state.withLock {
            $0.running = true
            $0.lastHeartbeat = now
        }
        let sampler = MainThreadSampler()
        let thread = Thread { [self] in watch(sampler: sampler) }
        thread.name = "Paseo stall recorder"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// Ends the background thread at its next tick.
    func stop() {
        state.withLock { $0.running = false }
    }

    /// Heartbeats the main thread has answered since `start()`.
    var heartbeats: Int { state.withLock { $0.heartbeats } }

    /// Runs on the main thread. A heartbeat that comes after a reported-length gap leaves a recovery for
    /// the background thread to write. Counts start again from zero.
    private func heartbeat() {
        let now = clock.now
        state.withLock {
            let gap = $0.lastHeartbeat.duration(to: now)
            if gap >= firstReport {
                $0.recovery = Recovery(length: gap, crumb: $0.crumb, open: capturesSessionOpen ? SessionOpenPhases.snapshot() : nil, at: now, wallTime: Date())
            }
            $0.lastHeartbeat = now
            $0.heartbeatPending = false
            $0.heartbeats += 1
            $0.crumb.counts = StallCounts()
            $0.crumb.composerMeasurements = 0
        }
    }

    /// The background thread: once per tick, writes a line when the gap since the last heartbeat reached
    /// the next report, and asks the main queue for a heartbeat a second after the last one, when none
    /// is waiting.
    private func watch(sampler: MainThreadSampler) {
        var answeredHeartbeats = 0
        var cpuBaseline = sampler.cpuMicroseconds()
        var stallSerial: UUID?
        var nextReport = 0

        while true {
            Thread.sleep(forTimeInterval: tick / .seconds(1))
            let now = clock.now
            let due: Due = state.withLock { [answeredHeartbeats, nextReport, cpuBaseline] in
                var due = Due(running: $0.running)
                guard $0.running else { return due }
                if $0.heartbeats != answeredHeartbeats {
                    due.answeredHeartbeat = $0.heartbeats
                    due.recovery = $0.recovery
                    $0.recovery = nil
                }
                let gap = $0.lastHeartbeat.duration(to: now)
                if due.answeredHeartbeat == nil, $0.heartbeatPending, nextReport < reportTimes.count, gap >= reportTimes[nextReport] {
                    // The queued heartbeat cannot update the recorder until the sample is taken.
                    let cpu = sampler.cpuMicroseconds()
                    let frameCount = sampler.capture()
                    due.stall = Stall(length: gap, crumb: $0.crumb,
                                      open: capturesSessionOpen ? SessionOpenPhases.snapshot() : nil,
                                      cpuMilliseconds: Self.cpuMilliseconds(from: cpuBaseline, to: cpu),
                                      frameCount: frameCount)
                }
                if !$0.heartbeatPending, gap >= heartbeatInterval {
                    $0.heartbeatPending = true
                    due.askForHeartbeat = true
                }
                return due
            }
            guard due.running else { return }

            // Sample once per answered heartbeat, off the main thread and outside the lock.
            // The first tick that sees the answer also supplies the recovery's CPU endpoint.
            let previousBaseline = cpuBaseline
            if let heartbeat = due.answeredHeartbeat {
                answeredHeartbeats = heartbeat
                cpuBaseline = sampler.cpuMicroseconds()
                nextReport = 0
            }
            if due.askForHeartbeat {
                DispatchQueue.main.async { [self] in heartbeat() }
            }

            // Lines are built and written here, off the main thread.
            var lines: [StallLine] = []
            if let recovery = due.recovery {
                lines.append(line(.recovered, length: recovery.length, crumb: recovery.crumb, open: recovery.open,
                                  at: recovery.at, wallTime: recovery.wallTime, stallSerial: stallSerial ?? UUID(),
                                  cpuMilliseconds: Self.cpuMilliseconds(from: previousBaseline, to: cpuBaseline)))
            }
            if due.answeredHeartbeat != nil { stallSerial = nil }
            if let stall = due.stall {
                let serial = stallSerial ?? UUID()
                stallSerial = serial
                lines.append(line(.stall, length: stall.length, crumb: stall.crumb, open: stall.open, at: now,
                                  wallTime: Date(), stallSerial: serial, cpuMilliseconds: stall.cpuMilliseconds,
                                  mainThreadStack: sampler.resolve(stall.frameCount)))
                // If the watchdog ran late, one stack describes this moment.
                repeat { nextReport += 1 } while nextReport < reportTimes.count && stall.length >= reportTimes[nextReport]
            }
            if !lines.isEmpty { write(lines) }
        }
    }

    static func reportSchedule() -> [Duration] {
        ([5, 10, 15, 20] + Array(stride(from: 30, through: 300, by: 30))).map { .seconds($0) }
    }

    private static func cpuMilliseconds(from baseline: UInt64?, to sample: UInt64?) -> Int? {
        guard let baseline, let sample, sample >= baseline else { return nil }
        return Int((sample - baseline) / 1_000)
    }

    // MARK: Lines

    private func line(_ kind: StallLine.Kind, length: Duration, crumb: Breadcrumb, open: SessionOpenPhases.Snapshot?, at now: SuspendingClock.Instant,
                      wallTime: Date, stallSerial: UUID, cpuMilliseconds: Int?,
                      mainThreadStack: StallMainThreadStack? = nil) -> StallLine {
        let tools = crumb.tools?.counts()
        return StallLine(
            kind: kind, seconds: Self.seconds(length), wallTime: wallTime.formatted(.iso8601),
            app: AppBuild.applicationIdentifier, version: AppBuild.version, build: AppBuild.buildNumber,
            page: crumb.page, host: crumb.host, session: crumb.session,
            timelineSession: crumb.timelineSession, displayItems: crumb.displayItems,
            followingBottom: crumb.followingBottom, textSelected: crumb.textSelected,
            lastAction: crumb.lastAction,
            lastActionAgeSeconds: crumb.lastActionAt.map { Self.seconds($0.duration(to: now)) },
            footprintMB: SessionOpenPhases.footprintMB(),
            counts: crumb.counts, viewportHeights: crumb.viewportHeights,
            launch: crumb.launch?.line(at: now), open: open?.line(at: now), mainThreadStack: mainThreadStack,
            stallSerial: stallSerial, wallMilliseconds: Int((length / .milliseconds(1)).rounded()),
            mainThreadCPUMilliseconds: cpuMilliseconds, mountedFirstDisplayIndex: crumb.mountedRange?.first,
            mountedLastDisplayIndex: crumb.mountedRange?.last,
            longestExpandedToolGroup: tools?.longestExpandedGroup, diffLinesOffered: tools?.diffLines,
            toolInputFieldsOffered: tools?.inputFields, composerMeasurements: crumb.composerMeasurements)
    }

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Paseo", category: "stalls")

    /// To the file, the unified log and the in-app log that 「导出诊断信息」 exports.
    private func write(_ lines: [StallLine]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = lines.compactMap { (try? encoder.encode($0)).flatMap { String(data: $0, encoding: .utf8) } }
        for line in text {
            Self.logger.notice("\(line, privacy: .public)")
            AppLog.shared.record("stalls", line)
        }
        do { try Self.append(text, to: file, keeping: keptLines) }
        catch { Self.logger.error("Could not write \(self.file.path, privacy: .public): \(error.localizedDescription, privacy: .public)") }
    }

    /// Appends lines to a JSON-lines file and keeps only its last `limit` lines. Rewrites the whole
    /// file, which holds at most `limit` short lines and is written only during a stall.
    static func append(_ lines: [String], to file: URL, keeping limit: Int) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing = (try? String(contentsOf: file, encoding: .utf8))?
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init) ?? []
        let kept = (existing + lines).suffix(limit)
        try (kept.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    private static func seconds(_ duration: Duration) -> Double {
        ((duration / .seconds(1)) * 10).rounded() / 10
    }
}

/// Counts since the last heartbeat. Each is a state write the hang diagnosis named.
struct StallCounts: Codable, Equatable, Sendable {
    var viewportHeightWrites = 0
    var timelineRevisions = 0
    var programmaticScrolls = 0
    var scrollPositionChanges = 0
    var selectionPreferenceChanges = 0
    var rowsAppeared = 0
    var rowsDisappeared = 0
    var rowFrameReports = 0
    var olderPagesLoaded = 0
    var linkHoverTaskReplacements = 0
}

/// One line of `stalls.jsonl`.
struct StallLine: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// Written while the main thread is still stuck.
        case stall
        /// Written once the main thread answered; `seconds` is the stall's whole length.
        case recovered
    }

    var kind: Kind
    /// For a stall line, seconds since the last heartbeat; for a recovery, the gap the heartbeat ended.
    /// Either includes up to one second of the heartbeat's own period.
    var seconds: Double
    var wallTime: String
    var app: String?
    var version: String?
    var build: String?
    /// The page in front, and its host and session when it shows one.
    var page: String?
    var host: String?
    var session: String?
    /// The session whose timeline last ran its body, its display item count and follow state.
    var timelineSession: String?
    var displayItems: Int?
    var followingBottom: Bool?
    var textSelected: Bool
    var lastAction: StallRecorder.Action?
    var lastActionAgeSeconds: Double?
    var footprintMB: Int?
    /// Counted since the last heartbeat: for a stall line, inside the stall so far.
    var counts: StallCounts
    /// The last eight viewport heights written, oldest first. Kept across heartbeats.
    var viewportHeights: [Double]
    /// Phase, milestone milliseconds from entry, and Keychain call count and milliseconds.
    var launch: String?
    /// Phase, request kind, wire bytes/entries/pages, milestone milliseconds and footprints.
    var open: String?
    var mainThreadStack: StallMainThreadStack?
    /// One identifier shared by the stall's samples and its recovery, even in a log spanning app launches.
    var stallSerial: UUID?
    var wallMilliseconds: Int?
    /// User plus system CPU time since the watchdog observed the last answered heartbeat.
    var mainThreadCPUMilliseconds: Int?
    /// Inclusive zero-based display indices in the timeline's slice. An empty slice has no bounds.
    var mountedFirstDisplayIndex: Int?
    var mountedLastDisplayIndex: Int?
    /// The tool previews the mounted items draw expanded: the rows in the longest expanded tool group,
    /// the diff lines its edit previews draw (up to 400 each), and the unknown-tool input fields.
    var longestExpandedToolGroup: Int?
    var diffLinesOffered: Int?
    var toolInputFieldsOffered: Int?
    /// Size requests the session composer answered since the last heartbeat: for a stall line, inside the
    /// stall so far. Each is answered from the composer's measurement at that width when it has one.
    var composerMeasurements: Int?
}

private struct Breadcrumb: Sendable {
    var page: String?
    var host: String?
    var session: String?
    var timelineSession: String?
    var displayItems: Int?
    var mountedRange: Range<Int>?
    var followingBottom: Bool?
    var tools: ToolPreviewWindow?
    var textSelected = false
    var lastAction: StallRecorder.Action?
    var lastActionAt: SuspendingClock.Instant?
    var counts = StallCounts()
    var composerMeasurements = 0
    var viewportHeights: [Double] = []
    var launch: LaunchPhases?

    mutating func count(_ counter: StallRecorder.Counter, value: CGFloat?) {
        switch counter {
        case .viewportHeight:
            counts.viewportHeightWrites += 1
            if let value {
                viewportHeights.append(Double(value))
                if viewportHeights.count > 8 { viewportHeights.removeFirst() }
            }
        case .timelineRevision: counts.timelineRevisions += 1
        case .scrollPosition: counts.scrollPositionChanges += 1
        case .rowAppeared: counts.rowsAppeared += 1
        case .rowDisappeared: counts.rowsDisappeared += 1
        case .rowFrame: counts.rowFrameReports += 1
        case .olderPage: counts.olderPagesLoaded += 1
        case .linkHoverTask: counts.linkHoverTaskReplacements += 1
        }
    }
}

/// What one tick of the background thread found under the lock.
private struct Due: Sendable {
    var running: Bool
    var askForHeartbeat = false
    var answeredHeartbeat: Int?
    var recovery: Recovery?
    var stall: Stall?
}

private struct Stall: Sendable {
    var length: Duration
    var crumb: Breadcrumb
    var open: SessionOpenPhases.Snapshot?
    var cpuMilliseconds: Int?
    var frameCount: Int
}

private struct Recovery: Sendable {
    var length: Duration
    var crumb: Breadcrumb
    var open: SessionOpenPhases.Snapshot?
    var at: SuspendingClock.Instant
    var wallTime: Date
}

private struct State: Sendable {
    var running = false
    var crumb = Breadcrumb()
    var lastHeartbeat: SuspendingClock.Instant
    /// A heartbeat is queued on the main thread and has not run yet; at most one is.
    var heartbeatPending = false
    var heartbeats = 0
    /// A stall the main thread came back from, for the background thread to write.
    var recovery: Recovery?
}
