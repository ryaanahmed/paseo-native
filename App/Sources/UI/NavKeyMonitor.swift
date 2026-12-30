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
        let keys = model.keyboard
        let mode = mode(of: window, controlHoldsKeys: keys.controlHoldsKeys)
        if mode == .text {
            if let taken = rightPaneKey(event, in: window, model: model) { return taken ? nil : event }
            // Text mode: nothing is read from the event but its key code.
            if event.keyCode != NavKeyPress.escapeKeyCode { return event }
        } else if keys.pane == .right {
            // A click took the keyboard from the right pane's list: the main pane has the keys again.
            keys.pane = .main
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let press = NavKeyPress(characters: event.charactersIgnoringModifiers ?? "", keyCode: event.keyCode,
                                command: flags.contains(.command), option: flags.contains(.option),
                                control: flags.contains(.control), shift: flags.contains(.shift))
        guard let action = NavKeys.action(press, mode: mode, pane: model.keyboard.pane, main: model.navMainPage) else {
            return event
        }
        // Leave disabled reader shortcuts to the window, including repeats of a held key.
        switch action {
        case .answer, .archive:
            guard model.inbox.canActOnConversation, !event.isARepeat else { return event }
        default: break
        }
        if action == .leaveText { return leaveText(event, in: window, model: model) }
        if case .cyclePane(let direction) = action {
            cyclePane(direction, in: window, model: model)
            return nil
        }
        model.performNav(action)
        return nil
    }

    // MARK: Panes

    /// Tab and Shift+Tab: the next or previous pane that is shown, wrapping around. The sidebar and the main pane
    /// take nav mode's keys; the right pane takes the keyboard as its own list, whose selected row is its mark.
    /// The right pane counts as shown only while it shows a list (Changes or Files).
    func cyclePane(_ direction: Int, in window: NSWindow, model: AppModel) {
        let anchors = paneAnchors(in: window)
        var shown: [NavPane] = []
        if anchors[.sidebar] != nil { shown.append(.sidebar) }
        shown.append(.main)
        let rightList = anchors[.right].flatMap { list(in: $0, window: window) }
        if rightList != nil { shown.append(.right) }

        let keys = model.keyboard
        let next = NavKeys.nextPane(from: keys.pane, shown: shown, direction: direction)
        if next == .right, let rightList {
            window.makeFirstResponder(rightList)
            keys.pane = .right
            return
        }
        if keys.pane == .right { window.makeFirstResponder(nil) }
        model.performNav(.focus(next))
    }

    /// Tab, Shift+Tab and Esc while the right pane's list has the keyboard, which is text mode: Tab and Shift+Tab
    /// move to the next pane, and Esc gives the keys to the main pane. Nil for every other key, and for a list
    /// anywhere else; true when the key was taken. Only these three keys look for the pane, so other keys cost a
    /// type check.
    private func rightPaneKey(_ event: NSEvent, in window: NSWindow, model: AppModel) -> Bool? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let escape = event.keyCode == NavKeyPress.escapeKeyCode
        guard event.keyCode == NavKeyPress.tabKeyCode || (escape && !flags.contains(.shift)),
              flags.intersection([.command, .option, .control]).isEmpty,
              let list = window.firstResponder as? NSTableView,
              let anchor = paneAnchors(in: window)[.right], Self.contains(anchor, list) else { return nil }
        model.keyboard.pane = .right
        if event.keyCode == NavKeyPress.tabKeyCode {
            cyclePane(flags.contains(.shift) ? -1 : 1, in: window, model: model)
        } else {
            window.makeFirstResponder(nil)
            model.performNav(.leaveText)
        }
        return true
    }

    /// The panes the window shows, by the anchor each one carries. One walk of the window's views per Tab.
    private func paneAnchors(in window: NSWindow) -> [NavPane: NSView] {
        var found: [NavPane: NSView] = [:]
        func walk(_ view: NSView) {
            if let anchor = view as? NavPaneAnchor.AnchorView, !anchor.isHiddenOrHasHiddenAncestor { found[anchor.pane] = anchor }
            for sub in view.subviews { walk(sub) }
        }
        if let content = window.contentView { walk(content) }
        return found
    }

    /// The first list drawn inside a pane: a SwiftUI list is an AppKit table view.
    private func list(in anchor: NSView, window: NSWindow) -> NSTableView? {
        func walk(_ view: NSView) -> NSTableView? {
            if view.isHidden { return nil }
            if let table = view as? NSTableView, Self.contains(anchor, table) { return table }
            for sub in view.subviews { if let table = walk(sub) { return table } }
            return nil
        }
        return window.contentView.flatMap(walk)
    }

    /// Whether `view` is drawn inside the pane `anchor` covers. The anchor is the pane's background, beside its
    /// content rather than above it, so the test is by place in the window.
    private static func contains(_ anchor: NSView, _ view: NSView) -> Bool {
        let pane = anchor.convert(anchor.bounds, to: nil)
        let frame = view.convert(view.visibleRect.isEmpty ? view.bounds : view.visibleRect, to: nil)
        return pane.contains(NSPoint(x: frame.midX, y: frame.midY))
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

/// Marks the place of a pane Tab can move to: put behind the pane, as its background.
struct NavPaneAnchor: NSViewRepresentable {
    let pane: NavPane

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.pane = pane
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) { view.pane = pane }

    final class AnchorView: NSView {
        var pane = NavPane.main
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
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
