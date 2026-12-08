#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// A message with every block a reply draws.
private let richMessage = """
## Code flow

The reader asks the store for each size:

- `InboxTextSizes.size` answers from a kept layout
  - or lays every message out at the new width
1. Then the text view draws.

> Measured once per width.

```swift
func size(of text: String, width: CGFloat) -> CGSize {
    entry(text).held(at: width) ?? layOutAll(width)
}
```

| Step | Cost |
| --- | --- |
| lookup | 1 µs |
| layout | 2 ms |

---

See /home/owner/dev/app/App/Sources/UI/InboxView.swift:42 and run `/compact`.
"""

/// A message's text is drawn by the session's reply renderer: the same blocks, built into the same document.
@MainActor @Suite struct InboxMessageBlocksTests {
    static var palette: ReplyPalette { ReplyPalette.current(for: EnvironmentValues()) }

    /// The attributes at the first occurrence of `needle` in the document.
    static func attributes(of needle: String, in document: ReplyDocument) -> [NSAttributedString.Key: Any] {
        let range = (document.text.string as NSString).range(of: needle)
        #expect(range.location != NSNotFound, "\(needle) is drawn")
        guard range.location != NSNotFound else { return [:] }
        return document.text.attributes(at: range.location, effectiveRange: nil)
    }

    @Test func everyBlockKindIsBuiltAsAReplyBuildsIt() throws {
        let document = inboxDocument(richMessage, palette: Self.palette)
        // The session's reply view builds the same text from the same blocks.
        let reply = ReplyDocumentCache().document(MarkdownBlock.parse(richMessage), query: "", environment: EnvironmentValues())
        #expect(document.text.string == reply.text.string)
        #expect(document.codes == reply.codes)
        #expect(document.tables == reply.tables)

        // A fenced code block: one code range in the code face, with its language label.
        #expect(document.codes.count == 1)
        #expect(document.codes.first?.text.hasPrefix("func size(of text: String") == true)
        let code = try #require(Self.attributes(of: "entry(text)", in: document)[.font] as? NSFont)
        #expect(code.pointSize == Theme.code)
        // A table: one attachment the reply's table view draws.
        #expect(document.tables.count == 1)
        #expect(document.tables.first?.rows == [["Step", "Cost"], ["lookup", "1 µs"], ["layout", "2 ms"]])
        // A heading in the larger bold face; list items with their markers and indents; a quote set in and muted.
        let heading = try #require(Self.attributes(of: "Code flow", in: document)[.font] as? NSFont)
        #expect(heading.pointSize == Theme.content + 3)
        #expect(document.text.string.contains("•  "))
        #expect(document.text.string.contains("1.  Then the text view draws."))
        let nested = try #require(Self.attributes(of: "or lays every", in: document)[.paragraphStyle] as? NSParagraphStyle)
        #expect(nested.firstLineHeadIndent == 14)
        let quote = Self.attributes(of: "Measured once per width.", in: document)
        #expect((quote[.paragraphStyle] as? NSParagraphStyle)?.headIndent == 10)
        #expect((quote[.foregroundColor] as? NSColor) == Self.palette.color(Theme.muted))
        // An absolute path is a file link; a slash command stays inline code, with no session to run it in.
        let path = Self.attributes(of: "/home/owner/dev/app/App/Sources/UI/InboxView.swift", in: document)
        let link = try #require(path[.link] as? URL)
        #expect(FileLink.parse(link)?.path == "/home/owner/dev/app/App/Sources/UI/InboxView.swift")
        #expect(FileLink.parse(link)?.line == 42)
        let command = Self.attributes(of: "/compact", in: document)
        #expect(command[.link] == nil)
        #expect(command[.backgroundColor] != nil)
    }

    /// An image and a chart, which a reply draws in views of their own, are text in the reader's one text view.
    @Test func mediaBlocksAreDrawnAsText() {
        let blocks = inboxBlocks("Before\n\n![the chart](/tmp/chart.png)\n\nAfter")
        #expect(blocks == [.paragraph("Before"), .paragraph("[the chart](/tmp/chart.png)"), .paragraph("After")])
        let document = inboxDocument("![](/tmp/chart.png)", palette: Self.palette)
        #expect(document.text.string == "/tmp/chart.png")
        #expect((document.text.attribute(.link, at: 0, effectiveRange: nil) as? URL).flatMap(FileLink.parse)?.path == "/tmp/chart.png")
    }

    static func textViews(in view: NSView) -> [ReplyNativeTextView] {
        var found: [ReplyNativeTextView] = []
        if let text = view as? ReplyNativeTextView { found.append(text) }
        for sub in view.subviews { found += textViews(in: sub) }
        return found
    }

    /// In the real reader: each message draws in the reply's text view, with the table's grid and the code block's
    /// copy button, at the height the text view's own layout gives; a short note keeps its narrow bubble.
    @Test func theReaderDrawsTheBlocksInTheReplysTextView() async throws {
        let model = AppModel(testHosts: [])
        let messages: [JSONValue] = [
            .object(["id": "m-1", "from": "Tooling", "at": "2026-12-04T09:00:00Z", "text": .string(richMessage)]),
            .object(["id": "m-2", "from": "ryaan", "at": "2026-12-04T09:01:00Z", "text": "Go ahead."]),
        ]
        let conversation: JSONValue = .object(["id": "w-1", "kind": "mail", "subject": "Code flow", "seat": "Tooling",
                                               "state": "waiting_on_you", "updatedAt": "2026-12-04T09:01:00Z",
                                               "messages": .array(messages)])
        let plugin = FakeInboxPlugin(["get": conversation, "list": InboxModelTests.listJSON([])])
        await model.inbox.refresh(target: "winbox", client: InboxClient(transport: plugin))
        await model.inbox.select("w-1", client: InboxClient(transport: plugin))

        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 900), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: InboxView(model: model).environment(model).frame(width: 1100, height: 900))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 1100, height: 900)
        defer { window.contentView = nil; window.close() }

        #expect(await InboxConversationTests.until {
            view.layoutSubtreeIfNeeded()
            return Self.textViews(in: view).count == 2
        })
        let views = Self.textViews(in: view)
        let rich = try #require(views.first { $0.string.contains("Code flow") })
        let note = try #require(views.first { $0.string == "Go ahead." })

        // The table's grid and the code block's copy button sit in the text view, as in a reply.
        #expect(rich.subviews.contains { $0 is TableView })
        #expect(rich.subviews.filter { $0 is NSButton }.count == 1)
        #expect(rich.codes.count == 1)
        // Each text view is placed at the height its own layout gives the text at its width.
        for text in [rich, note] {
            let layout = try #require(text.layoutManager), container = try #require(text.textContainer)
            layout.ensureLayout(for: container)
            #expect(text.frame.height == ceil(layout.usedRect(for: container).height), "\(text.string.prefix(20))")
            #expect(container.containerSize.width == text.frame.width)
        }
        // A short note's bubble fits its text; the message with code and a table spans the column.
        #expect(note.frame.width < 120)
        #expect(rich.frame.width > 500)
    }
}
#endif
