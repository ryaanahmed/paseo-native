#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The inbox's index and reader with real views in the inbox tests' window, which is never
/// put on screen. Each key goes first to the key monitor, as the application sends it, and to the window only when
/// the monitor returns it.
@MainActor @Suite(.serialized) struct InboxNavigationWindowTests {
    static func press(_ monitor: NavKeyMonitor, _ window: NSWindow, _ characters: String, keyCode: UInt16,
                      shift: Bool = false) async {
        let flags: NSEvent.ModifierFlags = shift ? [.shift] : []
        let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                    windowNumber: window.windowNumber, context: nil, characters: characters,
                                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
        if let event = monitor.handle(down) { window.sendEvent(event) }
        let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: flags, timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, characters: characters,
                                  charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
        window.sendEvent(up)
        await InboxKeyboardTests.settle()
    }

    /// A key typed as text: its key code does not matter to the monitor in text mode.
    static func type(_ monitor: NavKeyMonitor, _ window: NSWindow, _ text: String) async {
        for c in text { await press(monitor, window, String(c), keyCode: 0) }
    }

    // MARK: The index and the reader

    /// The inbox in the window, read from `plugin`, with the monitor on it.
    static func inbox(_ plugin: any InboxTransport) async -> (AppModel, NavKeyMonitor, NSWindow, NSView) {
        let model = await InboxNavigationTests.model(plugin)
        let (window, view) = await InboxKeyboardTests.show(InboxView(model: model).environment(model))
        let monitor = NavKeyMonitor()
        monitor.register(window, model: model)
        window.makeFirstResponder(nil)
        return (model, monitor, window, view)
    }

    @Test func slashTypesInTheFilterEscClearsItAndReturnKeepsIt() async throws {
        // Subjects with no word in common, as "Subject b" would match "b" in every subject.
        let (model, monitor, window, _) = await Self.inbox(IndexInboxPlugin([
            InboxNavigationTests.conversation("a", "waiting_on_you", "10:00", subject: "Deload week"),
            InboxNavigationTests.conversation("b", "waiting_on_you", "12:00", subject: "Bench numbers"),
            InboxNavigationTests.conversation("c", "waiting_on_seat", "11:00", subject: "Squat plan"),
            InboxNavigationTests.conversation("d", "waiting_on_seat", "13:00", subject: "Release notes"),
        ]))
        defer { window.contentView = nil; model.inbox.filter = "" }
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids.count == 4 })

        // / puts the keyboard in the filter; what follows is text, j included.
        await Self.press(monitor, window, "/", keyCode: 44)
        #expect(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .text })
        await Self.type(monitor, window, "jb")
        #expect(await InboxKeyboardTests.until { model.inbox.filter == "jb" })
        #expect(model.keyboard.inboxRow == nil)
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids.isEmpty })

        // Esc clears it and returns to nav mode.
        await Self.press(monitor, window, "\u{1b}", keyCode: NavKeyPress.escapeKeyCode)
        #expect(await InboxKeyboardTests.until { model.inbox.filter.isEmpty })
        #expect(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .nav })
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids.count == 4 })

        // Return keeps the filter and gives the rows the keys.
        await Self.press(monitor, window, "/", keyCode: 44)
        #expect(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .text })
        await Self.type(monitor, window, "bench num")
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids == ["c:b"] })
        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode)
        #expect(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .nav })
        #expect(model.inbox.filter == "bench num")
        await Self.press(monitor, window, "j", keyCode: 38)
        #expect(model.keyboard.inboxRow == "c:b")
    }

    @Test func theReaderTakesTheWholePaneAndItsKeysThroughTheMonitor() async throws {
        let plugin = InboxNavigationTests.plugin()
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer { window.contentView = nil }
        model.inbox.drafts.setReply("", for: "b")
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids.count == 4 })

        // Enter opens b, the card, in place of the index.
        await Self.press(monitor, window, "j", keyCode: 38)
        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode)
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "b" })
        #expect(await InboxKeyboardTests.until { InboxRowProbe.frames["b-m-3"] != nil })
        // The reader's messages span the pane: no list beside them.
        let scroll = try #require(InboxSwitchingTests.conversationScroll(in: view))
        #expect(scroll.convert(scroll.bounds, to: nil).minX < 1)
        #expect(scroll.frame.width > 1000)

        // r: the reply box; Esc: back to nav mode with the draft kept.
        let editor = try #require(InboxKeyboardTests.find(NSTextView.self, in: view))
        await Self.press(monitor, window, "r", keyCode: 15)
        #expect(await InboxKeyboardTests.until { window.firstResponder === editor })
        await Self.type(monitor, window, "ok")
        #expect(await InboxKeyboardTests.until { editor.string == "ok" })
        await Self.press(monitor, window, "\u{1b}", keyCode: NavKeyPress.escapeKeyCode)
        #expect(await InboxKeyboardTests.until { window.firstResponder !== editor })
        #expect(model.inbox.drafts.reply("b") == "ok")
        model.inbox.drafts.setReply("", for: "b")

        // 2 answers the card at once.
        await Self.press(monitor, window, "2", keyCode: 19)
        #expect(await InboxKeyboardTests.until { model.inbox.openQuestion == nil })
        #expect(await plugin.calls.contains { $0.method == "answer" && $0.input["option"] == .number(2) })

        // e closes it and the index comes back. The answer moved b under the line (a, then d, b, c by time), so the
        // conversation after it there is c.
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.conversationIds == ["a", "d", "b", "c"] })
        await Self.press(monitor, window, "e", keyCode: 14)
        #expect(await InboxKeyboardTests.until { model.inbox.selection == nil })
        #expect(model.keyboard.inboxRow == "c:c")
        #expect(await InboxKeyboardTests.until { InboxKeyboardTests.find(NSTextView.self, in: view) == nil })
    }

    @Test func spacePagesALongMessageAndKJumpsToTheMessageAbove() async throws {
        let long = String(repeating: "A line of a long report that wraps across the reading column. ", count: 120)
        var conversation = InboxNavigationTests.conversation("l", "waiting_on_you", "09:00")
        conversation.messages = [
            .object(["id": "l-m-1", "from": "Engine", "text": .string(long)]),
            .object(["id": "l-m-2", "from": "Engine", "text": .string(long)]),
        ]
        let (model, monitor, window, view) = await Self.inbox(IndexInboxPlugin([conversation]))
        defer { window.contentView = nil }
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids == ["c:l"] })
        await Self.press(monitor, window, "j", keyCode: 38)
        await Self.press(monitor, window, "o", keyCode: 31)
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "l" })
        #expect(await InboxKeyboardTests.until { InboxSwitchingTests.conversationScroll(in: view)?.documentView?.frame.height ?? 0 > 1500 })
        let scroll = try #require(InboxSwitchingTests.conversationScroll(in: view))
        func offset() -> CGFloat { scroll.contentView.bounds.minY }
        func last() -> CGFloat { (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height }
        #expect(await InboxKeyboardTests.until { last() - offset() < 32 }, "opens at the newest message")
        let viewport = scroll.contentView.bounds.height

        // Shift+Space pages up most of a screen; Space pages back down.
        let bottom = offset()
        await Self.press(monitor, window, " ", keyCode: NavKeyPress.spaceKeyCode, shift: true)
        #expect(await InboxKeyboardTests.until { abs(bottom - offset() - NavKeys.readerPage * viewport) < 4 },
                "\(bottom) → \(offset()) in \(viewport)")
        await Self.press(monitor, window, " ", keyCode: NavKeyPress.spaceKeyCode)
        #expect(await InboxKeyboardTests.until { abs(offset() - bottom) < 4 }, "\(offset()) vs \(bottom)")

        // k k: the newest message, then the one above it, whose top comes into view.
        await Self.press(monitor, window, "k", keyCode: 40)
        await Self.press(monitor, window, "k", keyCode: 40)
        #expect(model.keyboard.messageRow == "l-m-1")
        #expect(await InboxKeyboardTests.until { InboxRowProbe.frames["l-m-1"].map { abs($0.minY) < 30 } ?? false },
                "\(String(describing: InboxRowProbe.frames["l-m-1"]))")
    }

    // MARK: Renders for the owner to look at

    /// The index and the reader drawn to PNG files in the temporary directory, for a person to look at; the test
    /// checks only that each was drawn.
    @Test func rendersTheIndexAndTheReader() async throws {
        let plugin = IndexInboxPlugin([
            InboxNavigationTests.conversation("b", "waiting_on_you", "12:00", card: true,
                                              subject: "Skip week: what happens to the missed sessions?", snippet: "An athlete skips a whole week"),
            InboxNavigationTests.conversation("a", "waiting_on_you", "10:00", subject: "Release 1.8 is ready to land",
                                              snippet: "The suite passed twice"),
            InboxNavigationTests.conversation("d", "waiting_on_seat", "13:00", subject: "Lift preview fix", snippet: "Working on it"),
            InboxNavigationTests.conversation("c", "waiting_on_seat", "11:00", card: true, subject: "Plan check for the sidebar"),
        ])
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer { window.contentView = nil }
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids.count == 4 })
        await Self.press(monitor, window, "j", keyCode: 38)
        await Self.press(monitor, window, "j", keyCode: 38)
        try Self.savePNG(view, "paseo-inboxnav-index.png")

        await Self.press(monitor, window, "k", keyCode: 40)
        await Self.press(monitor, window, "o", keyCode: 31)
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "b" })
        await Self.press(monitor, window, "k", keyCode: 40)
        await InboxKeyboardTests.settle()
        try Self.savePNG(view, "paseo-inboxnav-reader.png")
    }

    static func savePNG(_ view: NSView, _ name: String) throws {
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let path = URL(fileURLWithPath: "/tmp").appendingPathComponent(name)
        try png.write(to: path)
        print("INBOXNAV render=\(path.path)")
        #expect(png.count > 10_000)
    }
}
#endif
