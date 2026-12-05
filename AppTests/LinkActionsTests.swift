import AppKit
import Darwin
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

// A link in a message reaches its view's link actions through the environment. These tests check two things:
// A table above a streaming reply keeps its geometry, and only the streaming table's changed cells do text
// work. Clicks in reply text still reach the same action in a session, workspace tab and subagent tab.

/// A session of question and reply turns, one reply per text.
@MainActor private func session(_ replies: [String]) -> AgentTimeline {
    var entries: [JSONValue] = []
    func add(_ item: JSONValue) {
        let seq = JSONValue.number(Double(entries.count))
        entries.append(["seqStart": seq, "seqEnd": seq, "item": item])
    }
    for (index, reply) in replies.enumerated() {
        add(["type": "user_message", "messageId": .string("prompt-\(index)"), "text": .string("Question \(index)")])
        add(["type": "assistant_message", "text": .string(reply)])
    }
    var timeline = AgentTimeline()
    timeline.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries),
                        "startCursor": ["seq": 0], "endCursor": ["seq": .number(Double(entries.count - 1))]])
    return timeline
}

/// Streams text onto the last reply of a mounted session, as the daemon's timeline events do.
@MainActor private final class ReplyStream {
    private let host: HostStore
    private let agentId: String
    private var seq: Int

    init(host: HostStore, agentId: String) {
        self.host = host
        self.agentId = agentId
        seq = host.timelines[agentId]?.rows.count ?? 0
    }

    func append(_ text: String) {
        _ = host.timelines[agentId]?.applyStream(
            ["epoch": "fixture", "seq": .number(Double(seq)),
             "event": ["type": "timeline", "item": ["type": "assistant_message", "text": .string(text)]]])
        seq += 1
    }

    var lastReply: String {
        guard let last = host.timelines[agentId]?.rows.last, case .assistantMessage(let text, _) = last.item else { return "" }
        return text
    }
}

/// One row of the study's table fixture: a short name, inline code, a sentence that wraps, bold or plain.
private func tableRow(columns: Int, row: Int) -> String {
    let cells = (0..<columns).map { column -> String in
        switch column % 4 {
        case 0: "item \(row)"
        case 1: "`Sources/Module\(row).swift`"
        case 2: "The reader keeps one cursor per file and moves it when page \(row) arrives."
        default: row.isMultiple(of: 3) ? "**done**" : "pending"
        }
    }
    return "| " + cells.joined(separator: " | ") + " |"
}

/// A header and `rows` body rows.
private func table(columns: Int, rows: Int) -> String {
    let header = "| " + (0..<columns).map { "Column \($0)" }.joined(separator: " | ") + " |"
    let rule = "|" + String(repeating: " --- |", count: columns)
    return ([header, rule] + (1...rows).map { tableRow(columns: columns, row: $0) }).joined(separator: "\n")
}

/// The work one change did on the main thread.
private struct Work {
    var cellBodies = 0
    var shapes = 0
    var breaks = 0
    var geometries = 0
    var sessionBodies = 0
    var rowBodies = 0
    var cpu = Duration.zero

    static func += (total: inout Work, step: Work) {
        total.cellBodies += step.cellBodies
        total.shapes += step.shapes
        total.breaks += step.breaks
        total.geometries += step.geometries
        total.sessionBodies += step.sessionBodies
        total.rowBodies += step.rowBodies
        total.cpu += step.cpu
    }
}

private func milliseconds(_ duration: Duration) -> String {
    String(format: "%.1f", Double(duration.components.seconds) * 1e3 + Double(duration.components.attoseconds) / 1e15)
}

/// Makes one change, then runs `passes` layout passes 10 ms apart so the updates it queued run and are counted.
@MainActor private func counted(_ view: NSView, passes: Int, _ change: () -> Void) async -> Work {
    let metrics = TimelineScrollMetrics()
    TimelineScrollMetrics.active = metrics
    defer { TimelineScrollMetrics.active = nil }
    let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    change()
    for _ in 0..<passes {
        view.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(10))
    }
    let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart
    return Work(cellBodies: metrics.count(of: "markdownTextBody"),
                shapes: metrics.count(of: "tableCellShape"), breaks: metrics.count(of: "tableCellBreak"),
                geometries: metrics.count(of: "tableGeometry"),
                sessionBodies: metrics.count(of: "sessionBody"), rowBodies: metrics.rows, cpu: .nanoseconds(Int64(cpu)))
}

@Suite(.serialized) @MainActor struct LinkActionsTableTests {
    /// Appends to the last reply run the session body but reuse the earlier table's view and geometry.
    @Test func appendsToAnotherReplyRunNoTableCellBody() async throws {
        try await withFullTimelineDetail {
            let fixture = try TimelineScrollFixture(timeline: session([table(columns: 5, rows: 9), "Short reply."]))
            defer { fixture.close() }
            _ = await fixture.settle(passes: 25) { false }
            let stream = ReplyStream(host: fixture.host, agentId: fixture.agent.id)
            // The first append turns the last reply from prepared to streamed; it is left out.
            stream.append(" Warm-up words.")
            _ = await fixture.settle(passes: 8) { false }

            let held = try #require(tableViews(in: fixture.view).first)
            let line = try #require(held.geometry?.lines[0].first)
            var total = Work()
            for step in 0..<10 {
                total += await counted(fixture.view, passes: 6) { stream.append(" More words arrive here \(step).") }
            }
            print("LINKACTIONS below table5x10 tenAppends cellBodies=\(total.cellBodies) shaped=\(total.shapes) broken=\(total.breaks) geometries=\(total.geometries) "
                  + "sessionBodies=\(total.sessionBodies) rowBodies=\(total.rowBodies) cpuPerAppend=\(milliseconds(total.cpu / 10))ms")
            #expect(stream.lastReply.hasSuffix("9."))
            // The appends did reach the session view, so the cells had a parent pass to skip.
            #expect(total.sessionBodies > 0)
            #expect(total.cellBodies == 0)
            #expect(total.shapes == 0)
            #expect(total.breaks == 0)
            #expect(total.geometries == 0)
            let mounted = try #require(tableViews(in: fixture.view).first)
            #expect(mounted === held)
            #expect(mounted.geometry?.lines[0].first?.line === line.line)
        }
    }

    /// An 8-column table receives real timeline stream events. Preparation skips the live tail, and the
    /// mounted view shapes only the appended row's distinct cells.
    @Test func appendedTableRowInASession() async throws {
        try await withFullTimelineDetail {
            let columns = 8
            let fixture = try TimelineScrollFixture(timeline: session([table(columns: columns, rows: 1)]))
            defer { fixture.close() }
            _ = await fixture.settle(passes: 20) { false }
            let stream = ReplyStream(host: fixture.host, agentId: fixture.agent.id)
            stream.append("\n" + tableRow(columns: columns, row: 2))
            _ = await fixture.settle(passes: 8) { false }

            var window = Work()
            var appends = 0
            let cache = fixture.display.renders
            var shapesPerRow: [Int] = []
            for row in 3...60 {
                let work = await counted(fixture.view, passes: 4) {
                    stream.append("\n" + tableRow(columns: columns, row: row))
                    if let rows = fixture.host.timelines[fixture.agent.id]?.rows, let live = rows.last {
                        #expect(cache.pending(rows, streaming: live.id).allSatisfy { $0.key.rowID != live.id })
                        #expect(cache.pending(rows, streaming: nil).first?.key.rowID == live.id)
                    }
                }
                window += work
                appends += 1
                shapesPerRow.append(work.shapes)
                #expect(work.cellBodies == 0)
                if row == 10 || row == 60 || row == 30 {
                    print("LINKACTIONS table8 rows=\(row) perAppend(last \(appends)) cellBodies=\(window.cellBodies / appends) "
                          + "shaped=\(window.shapes / appends) broken=\(window.breaks / appends) sessionBodies=\(window.sessionBodies / appends) "
                          + "rowBodies=\(window.rowBodies / appends) cpu=\(milliseconds(window.cpu / appends))ms "
                          + "lastRow cellBodies=\(work.cellBodies) shaped=\(work.shapes) broken=\(work.breaks) cpu=\(milliseconds(work.cpu))ms")
                    window = Work()
                    appends = 0
                }
            }
            #expect(stream.lastReply.hasSuffix(tableRow(columns: columns, row: 60)))
            #expect(shapesPerRow.allSatisfy { $0 > 0 && $0 <= columns }, "shapes per appended row: \(shapesPerRow)")
            let table = try #require(tableViews(in: fixture.view).first)
            #expect(table.geometry?.rowEdges.count == 62)
            #expect(table.geometry?.cells.contains { $0.text.string == "item 60" } == true)
        }
    }
}

/// A host with one session in a workspace at `/test/project`, its reply holding a link, and the model that
/// receives what a link click does.
@MainActor private final class LinkSurface {
    static let workspaceId = "w"
    let host: HostStore
    let model: AppModel
    let view = NSHostingView(rootView: AnyView(EmptyView()))
    private let window: NSWindow
    var workspaceRef: WorkspaceRef { WorkspaceRef(serverId: host.id, workspaceId: Self.workspaceId) }

    init() throws {
        host = HostStore(offer: .direct(serverId: "link-actions-test", endpoint: "localhost:1", useTls: false, password: nil),
                         label: "Fixture", clientId: "test", appVersion: "test")
        host.workspaces[Self.workspaceId] = try #require(Workspace(["id": "w", "projectId": "p", "workspaceDirectory": "/test/project"]))
        let agent = try #require(Agent(["id": "linked", "status": "idle", "title": "Links", "cwd": "/test/project/app",
                                        "workspaceId": .string(Self.workspaceId)]))
        host.agents[agent.id] = agent
        host.timelines[agent.id] = session(["See [the guide](https://example.com/guide) and `/test/project/README.md`."])
        model = AppModel(testHosts: [host])
        window = offscreenWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        view.sizingOptions = []
        window.contentView = view
        view.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
    }

    func show<V: View>(_ content: V) {
        view.rootView = AnyView(content.environment(model))
    }

    /// The reply's text view, once it is installed (a pass after the reply is first drawn).
    func reply() async throws -> ReplyNativeTextView {
        for _ in 0..<300 {
            view.layoutSubtreeIfNeeded()
            if let reply = descendants(view).first(where: { $0.string.contains("the guide") }) { return reply }
            try? await Task.sleep(for: .milliseconds(10))
        }
        throw LinkSurfaceError.noReply
    }

    /// Clicks `url` in the reply's text, as AppKit reports a link click to the text view's delegate.
    func click(_ url: URL, in reply: ReplyNativeTextView) throws {
        let delegate = try #require(reply.delegate)
        #expect(delegate.textView?(reply, clickedOnLink: url, at: 0) == true)
    }

    func close() {
        view.rootView = AnyView(EmptyView())
        window.close()
    }

    private func descendants(_ view: NSView) -> [ReplyNativeTextView] {
        (view as? ReplyNativeTextView).map { [$0] } ?? view.subviews.flatMap { descendants($0) }
    }
}

private enum LinkSurfaceError: Error { case noReply }

@Suite(.serialized) @MainActor struct LinkActionsClickTests {
    private let fileLink = URL(string: "paseo-file:/test/project/README.md:12")!
    private let webLink = URL(string: "https://example.com/guide")!

    /// A session on its own, as the message navigation window shows it: a file link opens the file at its
    /// line in the session's workspace, and "open in app" opens a browser tab there.
    @Test func sessionLinks() async throws {
        let surface = try LinkSurface()
        defer { surface.close() }
        surface.show(AgentView(host: surface.host, agentId: "linked", workspace: surface.model.workspace(surface.workspaceRef)))
        let reply = try await surface.reply()

        try surface.click(fileLink, in: reply)
        #expect(surface.model.selectedTab(surface.workspaceRef) == .file("/test/project/README.md"))
        #expect(surface.model.fileLines["/test/project/README.md"] == 12)

        let openInApp = try #require(reply.openInApp)
        openInApp(webLink)
        #expect(surface.model.selectedTab(surface.workspaceRef) == .browser("https://example.com/guide"))
    }

    /// The same session as a workspace tab draws it.
    @Test func workspaceTabLinks() async throws {
        let surface = try LinkSurface()
        defer { surface.close() }
        surface.show(NavigationStack { AgentDetailView(host: surface.host, ref: AgentRef(serverId: surface.host.id, agentId: "linked")) })
        let reply = try await surface.reply()

        try surface.click(fileLink, in: reply)
        #expect(surface.model.selectedTab(surface.workspaceRef) == .file("/test/project/README.md"))
        #expect(surface.model.fileLines["/test/project/README.md"] == 12)

        let openInApp = try #require(reply.openInApp)
        openInApp(webLink)
        #expect(surface.model.selectedTab(surface.workspaceRef) == .browser("https://example.com/guide"))
    }

    /// A provider subagent's transcript in its own tab: a relative file link opens relative to the parent
    /// session's cwd, and "open in app" opens a browser tab in the workspace.
    @Test func subagentTabLinks() async throws {
        let surface = try LinkSurface()
        defer { surface.close() }
        let key = HostStore.providerSubagentKey("linked", "task-1")
        surface.host.providerSubagentTimelines[key] = surface.host.timelines["linked"]
        surface.show(ProviderSubagentTab(host: surface.host, workspace: surface.model.workspace(surface.workspaceRef),
                                         parentAgentId: "linked", subagentId: "task-1"))
        let reply = try await surface.reply()

        try surface.click(URL(string: "paseo-file:Sources/Reader.swift:7")!, in: reply)
        #expect(surface.model.selectedTab(surface.workspaceRef) == .file("/test/project/app/Sources/Reader.swift"))
        #expect(surface.model.fileLines["/test/project/app/Sources/Reader.swift"] == 7)

        let openInApp = try #require(reply.openInApp)
        openInApp(webLink)
        #expect(surface.model.selectedTab(surface.workspaceRef) == .browser("https://example.com/guide"))
    }
}
