#if os(macOS)
import SwiftUI
import WebKit

struct FileHTMLPreview: NSViewRepresentable {
    let document: String
    let revision: UUID

    func makeCoordinator() -> Coordinator { Coordinator(document: document, revision: revision) }
    func makeNSView(context: Context) -> WKWebView { context.coordinator.controller.webView }
    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.update(document: document, revision: revision)
    }
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) { coordinator.reload?.cancel() }

    @MainActor final class Coordinator {
        let controller: VisualizationWebController
        private let iframe = PreviewFrame()
        private var revision: UUID
        var reload: Task<Void, Never>?

        init(document: String, revision: UUID) {
            self.revision = revision
            let configuration = WKWebViewConfiguration()
            let scripts = configuration.userContentController
            scripts.add(iframe, contentWorld: .defaultClient, name: "filePreviewReady")
            scripts.addUserScript(WKUserScript(source: """
                if (window !== window.top && window.parent === window.top)
                    window.webkit.messageHandlers.filePreviewReady.postMessage(null);
                """, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient))
            controller = VisualizationWebController(document: document, configuration: configuration)
        }

        func update(document: String, revision: UUID) {
            guard self.revision != revision else { return }
            self.revision = revision
            reload?.cancel()
            let web = controller.webView, iframe = self.iframe
            reload = Task {
                if let frame = iframe.frame {
                    let result = try? await web.callAsyncJavaScript(PreviewFrame.capture, arguments: [:],
                                                                   in: frame, contentWorld: .defaultClient)
                    guard !Task.isCancelled else { return }
                    iframe.viewport = result as? [String: Any]
                }
                guard !Task.isCancelled else { return }
                iframe.frame = nil
                web.loadHTMLString(document, baseURL: nil)
            }
        }
    }

    /// The isolated client world can restore the viewport of the sandboxed iframe without exposing a
    /// message handler or a reference to the outer document to the preview's scripts.
    private final class PreviewFrame: NSObject, WKScriptMessageHandler {
        var frame: WKFrameInfo?
        var viewport: [String: Any]?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard !message.frameInfo.isMainFrame else { return }
            frame = message.frameInfo
            guard let viewport, let web = message.webView else { return }
            self.viewport = nil
            web.callAsyncJavaScript(Self.restore, arguments: ["position": viewport], in: message.frameInfo,
                                    in: .defaultClient, completionHandler: nil)
        }

        static let capture = """
            const position = {x: scrollX, y: scrollY};
            const selected = window.getSelection();
            if (selected?.rangeCount && !selected.isCollapsed) {
                const range = selected.getRangeAt(0);
                const before = document.createRange();
                before.selectNodeContents(document.body);
                before.setEnd(range.startContainer, range.startOffset);
                position.start = before.toString().length;
                position.text = range.toString();
            }
            return position;
            """

        static let restore = """
            window.scrollTo(position.x, position.y);
            if (position.text) {
                const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
                const range = document.createRange();
                let offset = 0, started = false;
                while (walker.nextNode()) {
                    const node = walker.currentNode;
                    const end = offset + node.length;
                    if (!started && position.start < end) {
                        range.setStart(node, position.start - offset);
                        started = true;
                    }
                    const finish = position.start + position.text.length;
                    if (started && finish <= end) {
                        range.setEnd(node, finish - offset);
                        if (range.toString() === position.text) {
                            const selected = window.getSelection();
                            selected.removeAllRanges();
                            selected.addRange(range);
                        }
                        break;
                    }
                    offset = end;
                }
            }
            """
    }
}
#endif
