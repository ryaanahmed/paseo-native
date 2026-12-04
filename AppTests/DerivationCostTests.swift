import Testing
@testable import PaseoUI

/// The derivation cost log: one line per window whose derivations passed the threshold, written at the window's
/// end, and one summary after the first connection. Windows here are 200 ms with a 50 ms threshold.
@MainActor struct DerivationCostTests {
    @Test func aHeavyWindowIsLoggedOnceAtItsEnd() async {
        var lines: [String] = []
        var changes = 0
        let cost = DerivationCost(window: .milliseconds(200), threshold: .milliseconds(50), sessionChanges: { changes },
                                  log: { lines.append($0) })

        // A light window logs nothing.
        cost.record(.milliseconds(10))
        try? await Task.sleep(for: .milliseconds(300))
        #expect(lines.isEmpty)

        // A heavy one logs once, after it ends, with the whole window's figures.
        changes = 100
        cost.record(.milliseconds(30))
        changes = 400
        cost.record(.milliseconds(30))
        #expect(lines.isEmpty)
        changes = 1_000
        cost.record(.milliseconds(30))
        #expect(lines.isEmpty)
        #expect(await eventually { lines.count == 1 })
        #expect(lines.first?.hasPrefix("Whole-table derivations took 90 ms of the main thread in ") == true)
        #expect(lines.first?.hasSuffix(": 3 derivations, 900 session changes received") == true)
        try? await Task.sleep(for: .milliseconds(300))
        #expect(lines.count == 1)

        // The next heavy window logs again.
        cost.record(.milliseconds(60))
        #expect(await eventually { lines.count == 2 })
        #expect(cost.sinceLaunch.derivations == 5)
    }

    @Test func theLaunchSummaryIsLoggedOnceAfterTheFirstConnection() async {
        var lines: [String] = []
        let cost = DerivationCost(launchSummaryDelay: .milliseconds(100), sessionChanges: { 42 }, log: { lines.append($0) })
        cost.record(.milliseconds(5))
        cost.noteConnected()
        cost.record(.milliseconds(7))
        cost.noteConnected()
        #expect(await eventually { lines.count == 1 })
        #expect(lines.first?.hasSuffix("after the first connection: 2 derivations took 12 ms of the main thread; 42 session changes received") == true)
        cost.noteConnected()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(lines.count == 1)
    }
}
