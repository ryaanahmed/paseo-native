import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// Files open as tabs in the main tab bar; sessions and documents form two groups; `Close documents` clears files
/// and web pages.
@Suite(.serialized) @MainActor struct WorkspaceTabGroupTests {
    private let ws = WorkspaceRef(serverId: "sidebar-test", workspaceId: "p0-w0")

    private func model() throws -> AppModel {
        let model = try SidebarTestFixture.model(projects: 1)
        model.tabState = [:]
        return model
    }

    /// Every entry point (reply link, subagent link, files tree, diff open button, command palette) ends in
    /// `openFile`; each starts from the tab that entry point is used on and must land on a selected `.file` tab.
    @Test func eachOpenPathSelectsAFileTab() throws {
        let starts: [(path: String, from: WorkspaceTab?)] = [
            ("reply link", .agent("p0-w0-s0")),
            ("subagent link", .subagent(parent: "p0-w0-s0", id: "task-1")),
            ("files tree beside a session", .agent("p0-w0-s1")),
            ("files tab", .files),
            ("diff open button", .changes),
            ("command palette over a web page", .browser("http://localhost:3000")),
            ("command palette over another file", .file("/test/project-0/other.swift")),
            ("no tab selected", nil),
        ]
        for start in starts {
            let model = try model()
            if let from = start.from { model.select(from, in: ws) }
            let file = "/test/project-0/Sources/App.swift"
            model.openFile(file, line: 42, in: ws)

            #expect(model.selectedTab(ws) == .file(file), "\(start.path)")
            #expect(model.destination == .workspace(ws), "\(start.path)")
            #expect(model.tabs(ws).filter { $0 == .file(file) }.count == 1, "\(start.path)")
            #expect(model.fileLines[file] == 42, "\(start.path)")
        }
    }

    @Test func reopeningAnOpenFileSelectsItsTab() throws {
        let model = try model()
        model.openFile("/a.swift", line: nil, in: ws)
        model.openFile("/b.swift", line: nil, in: ws)
        model.select(.agent("p0-w0-s0"), in: ws)
        model.openFile("/a.swift", line: nil, in: ws)
        #expect(model.selectedTab(ws) == .file("/a.swift"))
        #expect(model.tabs(ws).filter { $0.closesWithDocuments } == [.file("/a.swift"), .file("/b.swift")])
    }

    @Test func sessionsComeBeforeDocumentsAndNewTabsJoinTheirGroup() throws {
        let model = try model()
        // An order saved before the groups existed, sessions and documents interleaved.
        model.tabState["sidebar-test:p0-w0"] = WorkspaceTabState(
            order: [.file("/a.swift"), .agent("p0-w0-s0"), .browser("http://localhost:3000"), .terminal("term-1"),
                    .changes, .agent("p0-w0-s1"), .draft("d1")],
            selected: .changes)
        #expect(model.tabs(ws) == [.agent("p0-w0-s0"), .terminal("term-1"), .agent("p0-w0-s1"), .draft("d1"),
                                    .file("/a.swift"), .browser("http://localhost:3000"), .changes])

        // A new file opens after the last document; a new session joins the end of the sessions.
        model.openFile("/b.swift", line: nil, in: ws)
        model.select(.draft("d2"), in: ws)
        #expect(model.tabs(ws) == [.agent("p0-w0-s0"), .terminal("term-1"), .agent("p0-w0-s1"), .draft("d1"), .draft("d2"),
                                    .file("/a.swift"), .browser("http://localhost:3000"), .changes, .file("/b.swift")])
    }

    @Test func dragReordersInsideAGroupOnly() throws {
        let model = try model()
        model.openFile("/a.swift", line: nil, in: ws)
        model.openFile("/b.swift", line: nil, in: ws)
        let before = model.tabs(ws)
        #expect(before == [.agent("p0-w0-s0"), .agent("p0-w0-s1"), .file("/a.swift"), .file("/b.swift")])

        // Across the divider, either way: nothing moves.
        model.moveTab(from: 3, to: 0, in: ws)
        model.moveTab(from: 0, to: 2, in: ws)
        #expect(model.tabs(ws) == before)

        model.moveTab(from: 3, to: 2, in: ws)
        model.moveTab(from: 1, to: 0, in: ws)
        #expect(model.tabs(ws) == [.agent("p0-w0-s1"), .agent("p0-w0-s0"), .file("/b.swift"), .file("/a.swift")])
    }

    @Test func closeDocumentsLeavesSessionsAndSelectsTheLastOne() throws {
        let model = try model()
        model.select(.terminal("term-1"), in: ws)
        model.moveTab(from: 2, to: 0, in: ws)
        model.openFile("/a.swift", line: nil, in: ws)
        model.select(.browser("http://localhost:3000"), in: ws)
        model.select(.changes, in: ws)
        model.openFile("/b.swift", line: nil, in: ws)
        #expect(model.tabs(ws) == [.terminal("term-1"), .agent("p0-w0-s0"), .agent("p0-w0-s1"),
                                    .file("/a.swift"), .browser("http://localhost:3000"), .changes, .file("/b.swift")])

        model.closeDocuments(in: ws)
        #expect(model.tabs(ws) == [.terminal("term-1"), .agent("p0-w0-s0"), .agent("p0-w0-s1"), .changes])
        #expect(model.selectedTab(ws) == .agent("p0-w0-s1"))
        #expect(model.destination == .agent(AgentRef(serverId: "sidebar-test", agentId: "p0-w0-s1")))
        #expect(model.hosts.first?.agents["p0-w0-s1"]?.archivedAt == nil)
    }

    @Test func closeDocumentsKeepsASelectedSession() throws {
        let model = try model()
        model.openFile("/a.swift", line: nil, in: ws)
        model.select(.agent("p0-w0-s0"), in: ws)
        model.closeDocuments(in: ws)
        #expect(model.tabs(ws) == [.agent("p0-w0-s0"), .agent("p0-w0-s1")])
        #expect(model.selectedTab(ws) == .agent("p0-w0-s0"))
    }

    /// The JSON an earlier build saved under `workspaceTabs`, with every tab kind, still decodes and groups.
    @Test func oldPersistedStateDecodes() throws {
        let saved = """
        {"sidebar-test:p0-w0":{"order":[{"file":{"_0":"/a.swift"}},{"agent":{"_0":"p0-w0-s0"}},{"changes":{}},\
        {"browser":{"_0":"http://localhost:3000"}},{"terminal":{"_0":"term-1"}},{"files":{}},\
        {"subagent":{"parent":"p0-w0-s0","id":"task-1"}},{"draft":{"_0":"d1"}}],\
        "selected":{"file":{"_0":"/a.swift"}}}}
        """
        let decoded = try JSONDecoder().decode([String: WorkspaceTabState].self, from: Data(saved.utf8))
        let state = try #require(decoded["sidebar-test:p0-w0"])
        #expect(state.selected == .file("/a.swift"))
        #expect(state.order.count == 8)

        let model = try model()
        model.tabState = decoded
        #expect(model.tabs(ws) == [.agent("p0-w0-s0"), .terminal("term-1"), .subagent(parent: "p0-w0-s0", id: "task-1"),
                                    .draft("d1"), .agent("p0-w0-s1"),
                                    .file("/a.swift"), .changes, .browser("http://localhost:3000"), .files])
        #expect(model.selectedTab(ws) == .file("/a.swift"))

        // The stored shape is unchanged: what this build writes, an earlier build reads the same way.
        let written = try JSONEncoder().encode(model.tabState)
        let reread = try JSONDecoder().decode([String: WorkspaceTabState].self, from: written)
        #expect(reread["sidebar-test:p0-w0"]?.order == state.order)
    }
}
