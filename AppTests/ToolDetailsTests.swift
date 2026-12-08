import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

@MainActor struct ToolDetailsTests {
    @Test func navigationAndFullOutputSurviveReplacement() throws {
        var timeline = AgentTimeline()
        let output = String(repeating: "long log\n", count: 1200) + "FINAL MARKER"
        timeline.applyPage(["direction": "tail", "epoch": "e", "entries": [
            ["seqStart": 0, "seqEnd": 0, "item": ["type": "reasoning", "text": "分析"]],
            ["seqStart": 1, "seqEnd": 1, "item": ["type": "tool_call", "callId": "tool", "name": "shell", "status": "completed", "detail": ["type": "shell", "command": "test", "output": .string(output)]]]
        ]])
        let rows = timeline.rows.filter(ToolDetailsSelection.isDetail)
        #expect(rows.count == 2)
        let row = try #require(rows.last)
        #expect(ToolDetailsSelection.text(row).contains("FINAL MARKER"))
        #expect(ToolDetailsSelection.text(row).contains(output))
        let lookup = ToolDetailsLookup()
        #expect(lookup.find(rows[0].id, in: timeline.rows)?.next == row.id)
        #expect(lookup.find(row.id, in: timeline.rows)?.previous == rows[0].id)
        #expect(lookup.find(row.id, in: timeline.rows)?.next == nil)
        #expect(lookup.find("missing", in: timeline.rows) == nil)
        // Older rows above move the selection; it is found again.
        let moved = Array(timeline.rows.prefix(1)) + timeline.rows
        #expect(lookup.find(row.id, in: moved)?.row.id == row.id)
        #expect(lookup.find(row.id, in: moved)?.previous == rows[0].id)
    }
}

@MainActor private final class DetailsTestSelection: ObservableObject {
    @Published var id: String?
}

@MainActor private struct DetailsTestHost: View {
    @ObservedObject var selection: DetailsTestSelection
    let rows: [TimelineRow]
    var body: some View {
        ScrollView {
            Text("会话正文").frame(maxWidth: .infinity, minHeight: 500)
        }
        .modifier(ToolDetailsPresenter(rows: rows, selectedID: $selection.id))
    }
}

@Suite(.serialized) @MainActor struct ToolDetailsLayoutTests {
    @Test(arguments: [760, 960]) func openAndClosePresenter(width: Int) async throws {
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "e", "entries": [
            ["seqStart": 0, "seqEnd": 0, "item": ["type": "reasoning", "text": "详情内容"]]
        ]])
        let row = try #require(timeline.rows.first)
        let selection = DetailsTestSelection()
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: CGFloat(width), height: 620),
                              styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: DetailsTestHost(selection: selection, rows: timeline.rows))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: CGFloat(width), height: 620)
        view.layoutSubtreeIfNeeded()
        await Task.yield()
        for _ in 0..<3 {
            selection.id = row.id
            view.layoutSubtreeIfNeeded()
            await Task.yield()
            view.layoutSubtreeIfNeeded()
            #expect(selection.id == row.id)
            #expect(view.frame.width == CGFloat(width))
            selection.id = nil
            view.layoutSubtreeIfNeeded()
            await Task.yield()
        }
    }
}

@MainActor private final class DetailsActionHost: ObservableObject {
    @Published var id: String?
    /// Bumped to run the session view's body again without changing the selection.
    @Published var pass = 0
}

@MainActor private enum DetailsReaderLog {
    static var bodies = 0
    /// The action each pass of the reader found, by identity.
    static var actions: Set<ObjectIdentifier> = []
    static var last: ToolDetailsAction?
}

/// Stands in for a tool group: reads the action from the environment, as a tool group does to open its details.
private struct DetailsReader: View {
    @Environment(\.toolDetailsAction) private var details
    var body: some View {
        let _ = DetailsReaderLog.bodies += 1
        let _ = details.map { DetailsReaderLog.actions.insert(ObjectIdentifier($0)); DetailsReaderLog.last = $0 }
        Text("工具")
    }
}

@MainActor private struct DetailsActionTestView: View {
    @ObservedObject var host: DetailsActionHost
    let rows: [TimelineRow]
    var body: some View {
        VStack {
            Text(verbatim: "\(host.pass)")
            DetailsReader()
        }
        .modifier(ToolDetailsPresenter(rows: rows, selectedID: $host.id))
    }
}

@Suite(.serialized) @MainActor struct ToolDetailsActionTests {
    /// The session view's body runs again on each stream chunk; the action a tool group reads is the same object
    /// each time, so the tool group does not run again. Opening through it selects the row.
    @Test func theActionKeepsItsIdentityAndOpensTheRow() async throws {
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "e", "entries": [
            ["seqStart": 0, "seqEnd": 0, "item": ["type": "reasoning", "text": "详情内容"]]
        ]])
        let row = try #require(timeline.rows.first)
        let host = DetailsActionHost()
        DetailsReaderLog.bodies = 0
        DetailsReaderLog.actions = []
        DetailsReaderLog.last = nil
        defer { DetailsReaderLog.last = nil }
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 620), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let view = NSHostingView(rootView: DetailsActionTestView(host: host, rows: timeline.rows))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        view.layoutSubtreeIfNeeded()
        await Task.yield()
        let mounted = DetailsReaderLog.bodies
        #expect(mounted > 0)

        // The session view's body runs five more times; the tool group does not.
        for _ in 0..<5 {
            host.pass += 1
            view.layoutSubtreeIfNeeded()
            await Task.yield()
        }
        #expect(DetailsReaderLog.bodies == mounted)
        #expect(DetailsReaderLog.actions.count == 1)

        // Opening through the action the tool group holds selects the row.
        let action = try #require(DetailsReaderLog.last)
        action.open(row.id)
        for _ in 0..<5 where host.id == nil {
            view.layoutSubtreeIfNeeded()
            await Task.yield()
        }
        #expect(host.id == row.id)
        #expect(DetailsReaderLog.actions.count == 1)
    }
}

@MainActor private final class DetailsStreamHost: ObservableObject {
    @Published var rows: [TimelineRow] = []
    @Published var id: String?
}

@MainActor private struct DetailsStreamView: View {
    @ObservedObject var host: DetailsStreamHost
    var body: some View {
        Text("会话正文").frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(ToolDetailsPresenter(rows: host.rows, selectedID: $host.id))
    }
}

@Suite(.serialized) @MainActor struct ToolDetailsCostTests {
    /// The open panel on a 30,000-row session while 8 stream batches arrive: it finds the selected row
    /// and its neighbours without reading the session's rows on each pass, whether the selection is the
    /// newest tool call or one in an early turn.
    @Test func theOpenPanelReadsAFewRowsPerBatch() async throws {
        var timeline = longMixedSession(turns: 6_000)
        #expect(timeline.rows.count == 30_000)
        func isDetail(_ row: TimelineRow) -> Bool {
            switch row.item { case .toolCall, .reasoning: true; default: false }
        }
        let newest = try #require(timeline.rows.last(where: isDetail)?.id)
        let early = try #require(timeline.rows.dropFirst(15).first(where: isDetail)?.id)

        let host = DetailsStreamHost()
        host.rows = timeline.rows
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let view = NSHostingView(rootView: DetailsStreamView(host: host))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 1200, height: 700)
        view.layoutSubtreeIfNeeded()
        var seq = timeline.rows.count

        for (label, selected) in [("newest", newest), ("early", early)] {
            host.id = selected
            for _ in 0..<3 { view.layoutSubtreeIfNeeded(); await Task.yield() }
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            for i in 0..<8 {
                _ = timeline.applyStream(["epoch": "fixture", "seq": .number(Double(seq)),
                                          "event": ["type": "timeline", "item": ["type": "assistant_message", "text": .string(" chunk \(i)")]]])
                seq += 1
                host.rows = timeline.rows
                view.layoutSubtreeIfNeeded()
                await Task.yield()
                view.layoutSubtreeIfNeeded()
            }
            TimelineScrollMetrics.active = nil
            let bodies = metrics.count(of: "toolDetailsBody"), rows = metrics.count(of: "toolDetailRows")
            print("TOOLDETAILS \(label) batches=8 panelBodies=\(bodies) rowsRead=\(rows) of \(timeline.rows.count)")
            #expect(bodies > 0, "the panel is drawn")
            #expect(host.id == selected)
            #expect(rows <= 8 * 40, "rows read over 8 batches with the \(label) selection: \(rows)")
        }
    }
}
