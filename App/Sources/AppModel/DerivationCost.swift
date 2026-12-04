import Foundation
import os
import PaseoKit

/// What the whole-table derivations (the sidebar, the tab strips, the waiting count, the worker list, the inbox
/// groups) cost the main thread, for the log. Each followed derivation reports its time here.
///
/// Time is summed in windows of five seconds, each starting at the first derivation after the previous window
/// ended. A window whose derivations took more than a second is logged once, at its end: from a task that sleeps
/// to the end of that window only, or from the first derivation after it if the main thread is still busy. A
/// summary since launch is logged once, 120 seconds after the first host connects. The lines carry counts and
/// times only, no session content.
@MainActor final class DerivationCost {
    struct Totals: Equatable {
        var sessionChanges = 0
        var derivations = 0
        var time: Duration = .zero
    }

    let window: Duration
    let threshold: Duration
    let launchSummaryDelay: Duration
    /// Session changes received since launch, on every host.
    private let sessionChanges: @MainActor () -> Int
    private let log: @MainActor (String) -> Void
    private let clock = ContinuousClock()

    private(set) var sinceLaunch = Totals()
    private var windowStart: ContinuousClock.Instant?
    private var windowSessionChangesAtStart = 0
    private var current = Totals()
    private var windowReport: Task<Void, Never>?
    private var launchSummary: Task<Void, Never>?

    init(window: Duration = .seconds(5), threshold: Duration = .seconds(1), launchSummaryDelay: Duration = .seconds(120),
         sessionChanges: @escaping @MainActor () -> Int = { HostStore.sessionChangesSinceLaunch },
         log: @escaping @MainActor (String) -> Void = DerivationCost.write) {
        self.window = window
        self.threshold = threshold
        self.launchSummaryDelay = launchSummaryDelay
        self.sessionChanges = sessionChanges
        self.log = log
    }

    /// Adds one derivation that took `duration` of the main thread.
    func record(_ duration: Duration) {
        let now = clock.now
        if let start = windowStart, now >= start + window { closeWindow() }
        if windowStart == nil {
            windowStart = now
            windowSessionChangesAtStart = sessionChanges()
            current = Totals()
        }
        current.derivations += 1
        current.time += duration
        sinceLaunch.derivations += 1
        sinceLaunch.time += duration

        // The first time this window passes the threshold, arrange its line for the window's end.
        if current.time > threshold, windowReport == nil, let start = windowStart {
            let end = start + window
            let clock = self.clock
            windowReport = Task { [weak self] in
                try? await clock.sleep(until: end)
                guard !Task.isCancelled else { return }
                self?.closeWindow()
            }
        }
    }

    /// Starts the launch summary's wait at the first connection; later connections change nothing.
    func noteConnected() {
        guard launchSummary == nil else { return }
        let clock = self.clock
        let delay = launchSummaryDelay
        launchSummary = Task { [weak self] in
            try? await clock.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.sinceLaunch.sessionChanges = self.sessionChanges()
            self.log("Since launch, \(Self.seconds(delay)) s after the first connection: \(self.sinceLaunch.derivations) derivations took "
                + "\(Self.milliseconds(self.sinceLaunch.time)) ms of the main thread; \(self.sinceLaunch.sessionChanges) session changes received")
        }
    }

    /// Ends the current window, logging it when its derivations passed the threshold.
    private func closeWindow() {
        guard windowStart != nil else { return }
        current.sessionChanges = sessionChanges() - windowSessionChangesAtStart
        if current.time > threshold {
            log("Whole-table derivations took \(Self.milliseconds(current.time)) ms of the main thread in \(Self.seconds(window)) s: "
                + "\(current.derivations) derivations, \(current.sessionChanges) session changes received")
        }
        windowReport?.cancel()
        windowReport = nil
        windowStart = nil
    }

    private static func milliseconds(_ d: Duration) -> Int { Int((d / .milliseconds(1)).rounded()) }
    private static func seconds(_ d: Duration) -> Int { Int((d / .seconds(1)).rounded()) }

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Paseo", category: "derivations")

    /// To the unified log and to the in-app log that 「导出诊断信息」 exports.
    static func write(_ line: String) {
        logger.notice("\(line, privacy: .public)")
        AppLog.shared.record("derivations", line)
    }
}
