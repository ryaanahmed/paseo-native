import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

@Suite(.serialized) @MainActor struct ProviderSubagentTabTests {
    /// A subagent tab on a 2,000-row subagent timeline while 8 stream events arrive: each event builds
    /// the display items of the turn it changed, not of every row in the timeline.
    @Test func aStreamEventBuildsTheChangedTurnOnly() async throws {
        let host = HostStore(offer: .direct(serverId: "subagent-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "Fixture", clientId: "test", appVersion: "test")
        let model = AppModel(testHosts: [host])
        let key = HostStore.providerSubagentKey("parent", "child")
        let timeline = longMixedSession(turns: 400)
        #expect(timeline.rows.count == 2_000)
        host.providerSubagentTimelines[key] = timeline

        let mount = TimelineScrollMetrics()
        TimelineScrollMetrics.active = mount
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let view = NSHostingView(rootView: AnyView(ProviderSubagentTab(host: host, workspace: nil, parentAgentId: "parent",
                                                                     subagentId: "child").environment(model)))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        for _ in 0..<3 { view.layoutSubtreeIfNeeded(); await Task.yield() }
        TimelineScrollMetrics.active = nil

        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        var seq = timeline.rows.count
        for i in 0..<8 {
            _ = host.providerSubagentTimelines[key]?.applyStream(
                ["epoch": "fixture", "seq": .number(Double(seq)),
                 "event": ["type": "timeline", "item": ["type": "assistant_message", "text": .string(" chunk \(i)")]]])
            seq += 1
            view.layoutSubtreeIfNeeded()
            await Task.yield()
            view.layoutSubtreeIfNeeded()
        }
        TimelineScrollMetrics.active = nil
        let built = metrics.count(of: "buildRows")
        print("SUBAGENTTAB mount buildRows=\(mount.count(of: "buildRows")) events=8 buildRows=\(built) of \(timeline.rows.count)")
        #expect(mount.count(of: "buildRows") >= timeline.rows.count, "the first draw builds every row")
        #expect(built <= 8 * 20, "rows built over 8 stream events: \(built)")
    }
}
