// Where the Mac's nav keys are caught: one local key-down monitor for the app, which acts only on keys for a main
// window in nav mode and returns every other event untouched.
//
// A local monitor runs before the window dispatches the key, so it sees every key whatever has focus, and it is
// one place for the whole app. SwiftUI's own key handlers are no use here: they fire only while a focusable view
// has focus, and in nav mode the window itself is usually first responder. A subclassed window is not available
// to a SwiftUI window group.

#if os(macOS)
import AppKit
import SwiftUI

@MainActor final class NavKeyMonitor {
    static let shared = NavKeyMonitor()

    private var monitor: Any?
    private weak var model: AppModel?
    private let windows = NSHashTable<NSWindow>.weakObjects()
    /// Whether each responder class is SwiftUI's own (a hosting view, a focusable view), by class.
    private var swiftUIClasses: [ObjectIdentifier: Bool] = [:]

    /// A main window came on screen: its keys go through the monitor, which is installed once for the app.
    func attach(_ window: NSWindow, model: AppModel) {
        register(window, model: model)
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let taken = MainActor.assumeIsolated { self.map { $0.handle(event) == nil } ?? false }
                return taken ? nil : event
            }
        }
    }

    /// Makes `window` one whose keys `handle` acts on. Tests call this and `handle` without installing the monitor.
    func register(_ window: NSWindow, model: AppModel) {
        self.model = model
        windows.add(window)
    }

    /// One key: nil when nav mode took it, the event itself for the window to dispatch as before.
    func handle(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window, windows.contains(window), let model else { return event }
        let mode = mode(of: window, controlHoldsKeys: model.keyboard.controlHoldsKeys)
        // Text mode: nothing is read from the event but its key code.
        if mode == .text && event.keyCode != NavKeyPress.escapeKeyCode { return event }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let press = NavKeyPress(characters: event.charactersIgnoringModifiers ?? "", keyCode: event.keyCode,
                                command: flags.contains(.command), option: flags.contains(.option),
                                control: flags.contains(.control), shift: flags.contains(.shift))
        guard let action = NavKeys.action(press, mode: mode, pane: model.keyboard.pane, main: model.navMainPage) else {
            return event
        }
        if action == .leaveText { return leaveText(event, in: window, model: model) }
        model.performNav(action)
        return nil
    }

    /// Nav mode while nothing that takes typing or the arrow keys has the keyboard. A sheet, a popover and the
    /// command palette are windows of their own (or attached to this one), so their keys never reach nav mode.
    func mode(of window: NSWindow, controlHoldsKeys: Bool) -> NavMode {
        if window.attachedSheet != nil || controlHoldsKeys { return .text }
        guard let responder = window.firstResponder, responder !== window else { return .nav }
        // Reply text that can be selected but not edited takes no typing.
        if let text = responder as? NSTextView { return text.isEditable ? .text : .nav }
        // A list and any AppKit view of the app's own (the terminal, the browser) keep their keys.
        if responder is NSTableView { return .text }
        if let view = responder as? NSView { return isSwiftUI(view) ? .nav : .text }
        return .nav
    }

    private func isSwiftUI(_ view: NSView) -> Bool {
        let type = ObjectIdentifier(Swift.type(of: view))
        if let known = swiftUIClasses[type] { return known }
        let name = NSStringFromClass(Swift.type(of: view))
        let swiftUI = name.hasPrefix("SwiftUI.") || name.hasPrefix("_TtC7SwiftUI") || name.hasPrefix("_TtGC7SwiftUI")
        swiftUIClasses[type] = swiftUI
        return swiftUI
    }

    /// Esc in text mode. What the field's own Esc does comes first: an input method's text, the composer's
    /// completion list, the composer's interrupt of a running turn, the find bar closing. The composer leaves for
    /// nav mode itself when its Esc has nothing else to do. Any other text field leaves once the key has been
    /// dispatched, if it still has the keyboard with its text unchanged.
    private func leaveText(_ event: NSEvent, in window: NSWindow, model: AppModel) -> NSEvent? {
        guard let text = window.firstResponder as? NSTextView else {
            // A control in the Inbox holds the keys: Esc lets go of it.
            if model.keyboard.controlHoldsKeys {
                window.makeFirstResponder(nil)
                model.keyboard.controlHoldsKeys = false
                model.performNav(.leaveText)
                return nil
            }
            return event
        }
        if text.hasMarkedText() { return event }
        let composer = text is MacComposerEditor
        let before = composer ? "" : text.string
        DispatchQueue.main.async { [weak window, weak text, weak model] in
            guard let window, let model else { return }
            if !composer, let text, window.firstResponder === text, text.string == before {
                window.makeFirstResponder(nil)
            }
            if window.firstResponder !== text { model.performNav(.leaveText) }
        }
        return event
    }
}

/// Hands the main window to the key monitor once the root view is in it.
struct NavKeyWindowReader: NSViewRepresentable {
    let model: AppModel

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.model = model
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        weak var model: AppModel?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, let model { NavKeyMonitor.shared.attach(window, model: model) }
        }
    }
}
#endif
