#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The key monitor with real views, in the window the inbox keyboard tests use, which is never put on screen. Each
/// key goes first to the monitor, as the application sends it, and to the window only when the monitor returns it.
@MainActor @Suite(.serialized) struct NavKeysWindowTests {
    static func press(_ monitor: NavKeyMonitor, _ window: NSWindow, _ characters: String, keyCode: UInt16) async {
        let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                    windowNumber: window.windowNumber, context: nil, characters: characters,
                                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
        if let event = monitor.handle(down) { window.sendEvent(event) }
        let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, characters: characters,
                                  charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
        window.sendEvent(up)
        await InboxKeyboardTests.settle()
    }

    static func escape(_ monitor: NavKeyMonitor, _ window: NSWindow) async {
        await press(monitor, window, "\u{1b}", keyCode: NavKeyPress.escapeKeyCode)
    }

    /// A session that is not running, so Esc has no turn to interrupt.
    static func session() throws -> (AppModel, HostStore, Agent) {
        let host = HostStore(offer: .direct(serverId: "navkeys-window", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "Fixture", clientId: "test", appVersion: "test")
        let agent = try #require(Agent(["id": "navkeys-session", "status": "idle", "title": "Fixture", "cwd": "/test"]))
        host.agents[agent.id] = agent
        host.timelines[agent.id] = longMixedSession(turns: 3)
        let model = AppModel(testHosts: [host])
        model.saveDraft("", for: agent.id)
        model.destination = .agent(AgentRef(serverId: host.id, agentId: agent.id))
        return (model, host, agent)
    }

    @Test func typingInTheComposerTypesAndEscLeavesForNavMode() async throws {
        let (model, host, agent) = try Self.session()
        defer { model.saveDraft("", for: agent.id); model.flushDrafts() }
        let (window, view) = await InboxKeyboardTests.show(AgentView(host: host, agentId: agent.id, workspace: nil).environment(model))
        defer { window.contentView = nil }
        let monitor = NavKeyMonitor()
        monitor.register(window, model: model)
        let composer = try #require(InboxKeyboardTests.find(MacComposerEditor.self, in: view))
        window.makeFirstResponder(composer)
        model.keyboard.pane = .sidebar
        #expect(monitor.mode(of: window, controlHoldsKeys: false) == .text)

        // Nav keys typed in the composer are text.
        await Self.press(monitor, window, "j", keyCode: 38)
        await Self.press(monitor, window, "k", keyCode: 40)
        await Self.press(monitor, window, "i", keyCode: 34)
        #expect(await InboxKeyboardTests.until { composer.string == "jki" })
        #expect(model.keyboard.pane == .sidebar)
        #expect(model.destination == .agent(AgentRef(serverId: host.id, agentId: agent.id)))

        // Esc leaves the composer: nav mode, with the keys on the session's pane.
        await Self.escape(monitor, window)
        #expect(await InboxKeyboardTests.until { window.firstResponder !== composer })
        #expect(monitor.mode(of: window, controlHoldsKeys: false) == .nav)
        #expect(await InboxKeyboardTests.until { model.keyboard.pane == .main })
        #expect(composer.string == "jki")

        // Now j is a nav key: it is not typed.
        await Self.press(monitor, window, "j", keyCode: 38)
        #expect(composer.string == "jki")
    }

    @Test func escFromTheInboxReplyBoxLeavesForNavMode() async throws {
        let model = AppModel(testHosts: [])
        model.inbox.drafts.setReply("", for: "w-7")
        defer { model.inbox.drafts.setReply("", for: "w-7") }
        let plugin = FakeInboxPlugin(["get": try JSONValue.parse(InboxRecordTests.card), "list": InboxModelTests.listJSON([])])
        await model.inbox.refresh(target: "winbox", client: InboxClient(transport: plugin))
        await model.inbox.select("w-7", client: InboxClient(transport: plugin))
        let (window, view) = await InboxKeyboardTests.show(InboxView(model: model).environment(model))
        defer { window.contentView = nil }
        let monitor = NavKeyMonitor()
        monitor.register(window, model: model)
        let editor = try #require(InboxKeyboardTests.find(NSTextView.self, in: view))
        window.makeFirstResponder(editor)
        model.keyboard.pane = .sidebar

        await Self.press(monitor, window, "r", keyCode: 15)
        #expect(await InboxKeyboardTests.until { editor.string == "r" })
        await Self.escape(monitor, window)
        #expect(await InboxKeyboardTests.until { window.firstResponder !== editor })
        #expect(monitor.mode(of: window, controlHoldsKeys: model.keyboard.controlHoldsKeys) == .nav)
        #expect(await InboxKeyboardTests.until { model.keyboard.pane == .main })
        #expect(editor.string == "r")

        // r in nav mode puts the keyboard back in the reply box, without typing.
        model.destination = .inbox
        await Self.press(monitor, window, "r", keyCode: 15)
        #expect(await InboxKeyboardTests.until { window.firstResponder === editor })
        #expect(editor.string == "r")
    }

    @Test func sheetsAndOtherWindowsKeepTheirKeys() async throws {
        let (model, _, _) = try Self.session()
        let monitor = NavKeyMonitor()
        let window = InboxKeyboardTests.window
        let (_, _) = await InboxKeyboardTests.show(Text("x").environment(model))
        defer { window.contentView = nil }
        let i = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                 context: nil, characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1)!
        // A window the monitor was not given: untouched.
        #expect(monitor.handle(i) === i)
        monitor.register(window, model: model)
        window.makeFirstResponder(nil)
        #expect(monitor.mode(of: window, controlHoldsKeys: false) == .nav)
        #expect(monitor.mode(of: window, controlHoldsKeys: true) == .text)
        // With ⌘ held nothing is taken.
        let commandS = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                                        windowNumber: window.windowNumber, context: nil, characters: "s",
                                        charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1)!
        #expect(monitor.handle(commandS) === commandS)
        // A nav key in nav mode is taken.
        #expect(monitor.handle(i) == nil)
    }

    /// On the Mac Esc never interrupts a turn: with one running it leaves the composer and sends nothing. The session
    /// is on the fixture daemon, which counts the requests it receives.
    @Test func escWithATurnRunningLeavesTheComposerAndSendsNoInterrupt() async throws {
        let daemon = try DailyUseDaemon(id: "navkeys-running", historySize: 1)
        let host = HostStore(offer: .direct(serverId: daemon.id, endpoint: "localhost:1", useTls: false, password: nil),
                             label: daemon.id, clientId: "navkeys-test", appVersion: "test")
        host.openConnection = { _, hello in
            let connection = DaemonConnection(channel: daemon)
            try await connection.handshake(hello: hello, expectedServerId: daemon.id)
            return connection
        }
        defer { host.stop() }
        host.start()
        #expect(await InboxKeyboardTests.until { host.agents["agent-1"]?.status == .running })
        let model = AppModel(testHosts: [host])
        model.saveDraft("", for: "agent-1")
        model.destination = .agent(AgentRef(serverId: host.id, agentId: "agent-1"))
        let (window, view) = await InboxKeyboardTests.show(AgentView(host: host, agentId: "agent-1", workspace: nil).environment(model))
        defer { window.contentView = nil }
        let monitor = NavKeyMonitor()
        monitor.register(window, model: model)
        let composer = try #require(InboxKeyboardTests.find(MacComposerEditor.self, in: view))
        window.makeFirstResponder(composer)

        // Esc leaves the composer for nav mode and sends nothing to the daemon.
        await Self.escape(monitor, window)
        #expect(await InboxKeyboardTests.until { window.firstResponder !== composer })
        #expect(monitor.mode(of: window, controlHoldsKeys: false) == .nav)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await daemon.counts["cancel_agent_request"] == nil)

        // A second Esc, now in nav mode, sends nothing either.
        await Self.escape(monitor, window)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await daemon.counts["cancel_agent_request"] == nil)

        // The interrupt the stop button sends reaches the daemon and is counted, so the counts above would show one.
        try? await host.cancel("agent-1")
        #expect(await daemon.counts["cancel_agent_request"] == 1)
    }
}
#endif
