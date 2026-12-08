#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The inbox's keyboard in the real views, in a window that is never put on screen. The window reports itself key
/// so SwiftUI's focus runs as in a front window; AppKit's keyboard navigation setting is left as the Mac has it.
/// Buttons and pop-ups are drawn by the hosting view, so with one of them focused the hosting view is first
/// responder; the text box and the subject field are AppKit text views.
@MainActor @Suite struct InboxKeyboardTests {
    final class FrontWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var canBecomeKey: Bool { true }
    }

    static let window: FrontWindow = {
        // Sets the prohibited activation policy, so nothing can reach the screen.
        _ = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless])
        let window = FrontWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled],
                                 backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }()

    static func show<V: View>(_ root: V) async -> (FrontWindow, NSView) {
        let view = NSHostingView(rootView: root.frame(width: 1100, height: 700))
        view.sizingOptions = []
        window.contentView = view
        view.frame = window.contentView!.bounds
        view.layoutSubtreeIfNeeded()
        await settle()
        return (window, view)
    }

    /// Lets SwiftUI apply a focus change and redraw, for a step the test cannot see: a move between two controls
    /// the hosting view draws.
    static func settle() async { try? await Task.sleep(for: .milliseconds(300)) }

    /// Waits up to three seconds for a step the test can see; other suites share the main actor meanwhile.
    static func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<150 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    static func press(_ window: NSWindow, _ characters: String, keyCode: UInt16, shift: Bool = false, function: Bool = false) async {
        var flags: NSEvent.ModifierFlags = shift ? [.shift] : []
        if function { flags.formUnion([.function, .numericPad]) }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: characters,
                                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
            window.sendEvent(event)
        }
        await settle()
    }

    static func tab(_ window: NSWindow, backward: Bool = false) async {
        await press(window, backward ? "\u{19}" : "\t", keyCode: 48, shift: backward)
    }

    static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews { if let match = find(type, in: sub) { return match } }
        return nil
    }

    /// The reply or new message box: the editable text view. The reader's message text is in read-only ones.
    static func editor(in view: NSView) -> NSTextView? {
        if let text = view as? NSTextView, text.isEditable { return text }
        for sub in view.subviews { if let match = editor(in: sub) { return match } }
        return nil
    }

    /// A card, then the new message form in the same window, as one goes from the other in use.
    @Test func cardThenNewMessageWalkEveryControl() async throws {
        try await card()
        try await newMessage()
    }

    func newMessage() async throws {
        // The new message form: To, subject, text box, round again; ⌘N returns to To.
        let model = AppModel(testHosts: [])
        // Drafts outlive a run: start from an empty form.
        model.inbox.drafts.setNewMessage(InboxNewMessageDraft())
        let (window, view) = await Self.show(InboxWriteView().environment(model))
        defer { window.contentView = nil }
        let editor = try #require(Self.editor(in: view))
        func inSubject() -> Bool { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
        // The form opens in To, which the hosting view draws.
        #expect(await Self.until { window.firstResponder === view })

        // To → subject → text box, and typing lands in each.
        await Self.tab(window)
        #expect(await Self.until(inSubject))
        await Self.press(window, "s", keyCode: 1)
        await Self.tab(window)
        #expect(await Self.until { window.firstResponder === editor })
        await Self.press(window, "m", keyCode: 46)
        #expect(await Self.until { editor.string == "m" })

        // Tab leaves the text box without typing a tab: To (Send is disabled without a seat), and round to the
        // subject again.
        await Self.tab(window)
        #expect(await Self.until { window.firstResponder === view })
        #expect(editor.string == "m")
        await Self.tab(window)
        #expect(await Self.until(inSubject))

        // Shift+Tab walks back: To, the text box.
        for _ in 0..<2 { await Self.tab(window, backward: true) }
        #expect(await Self.until { window.firstResponder === editor })
        #expect(editor.string == "m")

        // ⌘N while the form is shown puts the keyboard back in To.
        model.inbox.newMessage()
        #expect(await Self.until { window.firstResponder === view })
    }

    /// A card: its answers, the text box and Archive.
    func card() async throws {
        let model = AppModel(testHosts: [])
        model.inbox.drafts.setReply("", for: "w-7")
        let plugin = FakeInboxPlugin(["get": try JSONValue.parse(InboxRecordTests.card), "list": InboxModelTests.listJSON([])])
        await model.inbox.refresh(target: "winbox", client: InboxClient(transport: plugin))
        await model.inbox.select("w-7", client: InboxClient(transport: plugin))
        let (window, view) = await Self.show(InboxView(model: model).environment(model))
        defer { window.contentView = nil }
        let editor = try #require(Self.editor(in: view))

        // From the text box, where r puts the keyboard, Shift+Tab goes back through answers 3, 2 and 1, which the
        // hosting view draws, and Tab comes forward through them to the text box.
        NotificationCenter.default.post(name: .focusInboxReply, object: nil)
        #expect(await Self.until { window.firstResponder === editor })
        for _ in 0..<3 { await Self.tab(window, backward: true) }
        #expect(await Self.until { window.firstResponder === view })
        for _ in 0..<3 { await Self.tab(window) }
        #expect(await Self.until { window.firstResponder === editor })

        // Tab past the text box (Send is disabled with no text) to Archive; reaching it closes nothing.
        await Self.tab(window)
        #expect(await Self.until { window.firstResponder === view })
        #expect(model.inbox.selection == .conversation("w-7"))

        // Shift+Tab back returns to the text box, with no tab typed into it.
        await Self.tab(window, backward: true)
        #expect(await Self.until { window.firstResponder === editor })
        #expect(editor.string.isEmpty)
    }
}
#endif
