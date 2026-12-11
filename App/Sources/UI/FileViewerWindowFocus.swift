#if os(macOS)
import SwiftUI

/// Only the window containing the mounted viewer can start its checks.
struct FileViewerWindowFocus: NSViewRepresentable {
    let changed: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) { view.changed = changed }
    static func dismantleNSView(_ view: Observer, coordinator: ()) { view.stop() }

    final class Observer: NSView {
        var changed: (@MainActor (Bool) -> Void)?
        private var observation: Task<Void, Never>?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let window {
                let center = NotificationCenter.default
                center.addObserver(self, selector: #selector(focusChanged), name: NSWindow.didBecomeKeyNotification, object: window)
                center.addObserver(self, selector: #selector(focusChanged), name: NSWindow.didResignKeyNotification, object: window)
            }
            // Attaching a representable can happen before SwiftUI has finished the pass.
            observation?.cancel()
            observation = Task { [weak self] in
                guard !Task.isCancelled else { return }
                self?.reportFocus()
            }
        }

        @objc private func focusChanged(_ notification: Notification) { reportFocus() }

        private func reportFocus() { changed?(window?.isKeyWindow == true) }

        func stop() {
            observation?.cancel()
            NotificationCenter.default.removeObserver(self)
            changed = nil
        }
    }
}
#endif
