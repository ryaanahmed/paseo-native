import AppKit

@MainActor
func offscreenWindow(contentRect: NSRect, styleMask: NSWindow.StyleMask) -> NSWindow {
    // AppKit needs an application object to lay out views. Prohibit windows onscreen and activation.
    let app = NSApplication.shared
    if app.activationPolicy() != .prohibited {
        precondition(app.setActivationPolicy(.prohibited), "XCTest must run with a prohibited activation policy")
    }
    return NSWindow(contentRect: contentRect, styleMask: styleMask, backing: .buffered, defer: false)
}
