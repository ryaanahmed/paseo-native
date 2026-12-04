import AppKit
import Darwin
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

// A link in a message reaches its view's link actions through the environment. These tests check two things:
// the actions keep their identity between passes, so a mounted table's cells do not run their bodies when
// another reply streams; and a click still reaches the same action in a session, a workspace tab and a
// provider subagent tab. Counts come from the client's debug counters: `markdownTextBody` per table cell
// text body, `tableCellSize` per size a table asks a cell for, `sessionBody` per session view body.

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
    var sizeRequests = 0
    var sessionBodies = 0
    var rowBodies = 0
    var cpu = Duration.zero

    static func += (total: inout Work, step: Work) {
        total.cellBodies += step.cellBodies
        total.sizeRequests += step.sizeRequests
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
    return Work(cellBodies: metrics.count(of: "markdownTextBody"), sizeRequests: metrics.count(of: "tableCellSize"),
                sessionBodies: metrics.count(of: "sessionBody"), rowBodies: metrics.rows, cpu: .nanoseconds(Int64(cpu)))
}

@Suite(.serialized) @MainActor struct LinkActionsTableTests {
    /// A 5 by 10 table sits above a short last reply that streams. Each append runs the session view's body;
    /// the table did not change, so none of its 50 cells runs its body.
    @Test func appendsToAnotherReplyRunNoTableCellBody() async throws {
        try await withFullTimelineDetail {
            let fixture = try TimelineScrollFixture(timeline: session([table(columns: 5, rows: 9), "Short reply."]))
            defer { fixture.close() }
            _ = await fixture.settle(passes: 25) { false }
            let stream = ReplyStream(host: fixture.host, agentId: fixture.agent.id)
            // The first append turns the last reply from prepared to streamed; it is left out.
            stream.append(" Warm-up words.")
            _ = await fixture.settle(passes: 8) { false }

            var total = Work()
            for step in 0..<10 {
                total += await counted(fixture.view, passes: 6) { stream.append(" More words arrive here \(step).") }
            }
            print("LINKACTIONS below table5x10 tenAppends cellBodies=\(total.cellBodies) sizeRequests=\(total.sizeRequests) "
                  + "sessionBodies=\(total.sessionBodies) rowBodies=\(total.rowBodies) cpuPerAppend=\(milliseconds(total.cpu / 10))ms")
            #expect(stream.lastReply.hasSuffix("9."))
            // The appends did reach the session view, so the cells had a parent pass to skip.
            #expect(total.sessionBodies > 0)
            #expect(total.cellBodies == 0)
        }
    }

    /// A measurement, not a gate on time: an 8-column table that streams from 2 to 60 body rows inside a
    /// session, the table size cache's fixture. Prints the work per appended row near 10 and near 60 rows.
    /// Each appended row runs the bodies of its own cells and no others.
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
            var cellBodiesPerRow: [Int] = []
            for row in 3...60 {
                let work = await counted(fixture.view, passes: 4) { stream.append("\n" + tableRow(columns: columns, row: row)) }
                window += work
                appends += 1
                cellBodiesPerRow.append(work.cellBodies)
                if row == 10 || row == 60 || row == 30 {
                    print("LINKACTIONS table8 rows=\(row) perAppend(last \(appends)) cellBodies=\(window.cellBodies / appends) "
                          + "sizeRequests=\(window.sizeRequests / appends) sessionBodies=\(window.sessionBodies / appends) "
                          + "rowBodies=\(window.rowBodies / appends) cpu=\(milliseconds(window.cpu / appends))ms "
                          + "lastRow cellBodies=\(work.cellBodies) sizeRequests=\(work.sizeRequests) cpu=\(milliseconds(work.cpu))ms")
                    window = Work()
                    appends = 0
                }
            }
            #expect(stream.lastReply.hasSuffix(tableRow(columns: columns, row: 60)))
            #expect(cellBodiesPerRow.allSatisfy { $0 <= columns }, "cell bodies per appended row: \(cellBodiesPerRow)")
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
