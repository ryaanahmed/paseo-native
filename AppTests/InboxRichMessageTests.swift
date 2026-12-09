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

/// A file link in a message opens the file in the panel beside the inbox, on the inbox's host, and the
/// conversation stays open where it was.
@MainActor @Suite struct InboxFilePanelTests {
    static let home = "/home/owner"
    static let seatDirectory = "/home/owner/dev/app"

    /// The inbox read from a host whose seat session works in `seatDirectory`, with a conversation open.
    static func model(seatAgentId: String? = "engine") async throws -> (AppModel, HostStore) {
        let host = InboxConversationTests.host()
        host.agents["engine"] = InboxModelTests.session("engine", ["cwd": .string(seatDirectory)])
        host.workspaces["w"] = try #require(Workspace(["id": "w", "projectId": "p", "workspaceDirectory": .string(seatDirectory)]))
        let model = AppModel(testHosts: [host])
        var conversation: [String: JSONValue] = [
            "id": "w-1", "kind": "mail", "subject": "s", "seat": "Engine", "state": "waiting_on_you",
            "messages": [["id": "m-1", "from": "Engine", "text": "See /home/owner/dev/app/notes.md"]],
        ]
        if let seatAgentId { conversation["seatAgentId"] = .string(seatAgentId) }
        var list = InboxModelTests.listJSON([("w-1", "waiting_on_you")])
        if seatAgentId == nil, case .object(var fields) = list {
            fields["seats"] = []
            list = .object(fields)
        }
        let plugin = FakeInboxPlugin(["list": list, "get": .object(conversation)])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        await model.inbox.select("w-1", client: InboxClient(transport: plugin))
        model.destination = .inbox
        try #require(model.inbox.open?.id == "w-1")
        return (model, host)
    }

    static func link(_ path: String) -> URL { URL(string: FileLink.scheme + ":" + path)! }

    @Test func pathsResolveOnTheInboxHostAgainstTheSeatsDirectory() async throws {
        let (model, host) = try await Self.model()
        #expect(model.inboxFileTarget("/etc/hosts")?.path == "/etc/hosts")
        #expect(model.inboxFileTarget("~/notes/today.md")?.path == "/home/owner/notes/today.md")
        #expect(model.inboxFileTarget("App/Sources/UI/InboxView.swift")?.path == "/home/owner/dev/app/App/Sources/UI/InboxView.swift")
        #expect(model.inboxFileTarget("./docs/../README.md")?.path == "/home/owner/dev/app/README.md")
        #expect(model.inboxFileTarget("/home/owner/dev/app/x.md")?.host === host)
    }

    /// With the seat's session not on the host there is no directory to take a relative path from: it stays
    /// relative, and the panel shows the host's answer for it.
    @Test func aRelativePathWithoutTheSeatsSessionStaysRelative() async throws {
        let (model, _) = try await Self.model(seatAgentId: nil)
        #expect(model.inboxFileTarget("docs/a.md")?.path == "docs/a.md")
        #expect(model.inboxFileTarget("/home/owner/dev/app/x.md")?.path == "/home/owner/dev/app/x.md")
    }

    @Test func aFileLinkOpensInThePanelAndTheConversationStays() async throws {
        let (model, host) = try await Self.model()
        func fileTabs() -> Int {
            model.tabState.values.reduce(0) { count, state in
                count + state.order.filter { if case .file = $0 { true } else { false } }.count
            }
        }
        let fileTabsBefore = fileTabs()

        #expect(model.openInboxLink(Self.link("/home/owner/dev/app/notes.md:12")))
        let notes = InboxFiles.Tab(serverId: host.id, path: "/home/owner/dev/app/notes.md")
        #expect(model.inbox.files.tabs == [notes])
        #expect(model.inbox.files.selected == notes)
        #expect(model.inbox.files.lines[notes] == 12)
        // The inbox stays in front with the conversation open; no workspace gains a tab.
        #expect(model.destination == .inbox)
        #expect(model.inbox.selection == .conversation("w-1"))
        #expect(model.inbox.open?.id == "w-1")
        #expect(fileTabs() == fileTabsBefore)

        // A file listed under a message opens the same way, relative to the seat's directory.
        model.openInboxFile("docs/plan.md:3")
        let plan = InboxFiles.Tab(serverId: host.id, path: "/home/owner/dev/app/docs/plan.md")
        #expect(model.inbox.files.tabs == [notes, plan])
        #expect(model.inbox.files.selected == plan)
        #expect(model.inbox.files.lines[plan] == 3)

        // The first file again comes to the front in its own tab, at its new line.
        let opens = model.inbox.files.opens
        #expect(model.openInboxLink(Self.link("/home/owner/dev/app/notes.md")))
        #expect(model.inbox.files.tabs == [notes, plan])
        #expect(model.inbox.files.selected == notes)
        #expect(model.inbox.files.lines[notes] == nil)
        #expect(model.inbox.files.opens == opens + 1)

        // A web link is not a file: it goes to the system, as before.
        #expect(!model.openInboxLink(URL(string: "https://example.com/docs/a.md")!))
        #expect(model.inbox.files.tabs == [notes, plan])
    }

    @Test func closingATabBringsItsNeighbourAndTheLastBringsBackTheTree() {
        let files = InboxFiles()
        for name in ["a", "b", "c"] { files.open("/w/" + name, line: nil, serverId: "h") }
        let a = InboxFiles.Tab(serverId: "h", path: "/w/a"), b = InboxFiles.Tab(serverId: "h", path: "/w/b")
        let c = InboxFiles.Tab(serverId: "h", path: "/w/c")
        files.select(b)
        files.close(b)
        #expect(files.selected == c)
        files.close(c)
        #expect(files.selected == a)
        files.close(a)
        // The fixed tabs stay: the tree shown last comes to the front and the panel stays open.
        #expect(files.isOpen)
        #expect(files.tabs.isEmpty)
        #expect(files.front == .tree(.docs))

        for index in 0...InboxFiles.maximumTabs { files.open("/w/\(index)", line: index, serverId: "h") }
        #expect(files.tabs.count == InboxFiles.maximumTabs)
        #expect(files.tabs.first?.path == "/w/1")
        #expect(files.lines.count == InboxFiles.maximumTabs)
    }

    /// In the real views: a click on a file link in a message's text view opens the panel beside the reader. The
    /// reader narrows to make room, and the conversation is still open at its newest message.
    @Test func aClickOnAFileLinkOpensThePanelBesideTheReader() async throws {
        let (model, _) = try await Self.model()
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 800), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: InboxView(model: model).environment(model).frame(width: 1400, height: 800))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 1400, height: 800)
        defer { window.contentView = nil; window.close() }

        #expect(await InboxConversationTests.until {
            view.layoutSubtreeIfNeeded()
            return !InboxMessageBlocksTests.textViews(in: view).isEmpty
        })
        let text = try #require(InboxMessageBlocksTests.textViews(in: view).first)
        let reader = try #require(text.enclosingScrollView)
        let widthBefore = reader.frame.width
        let index = (text.string as NSString).range(of: "/home/owner").location
        let link = try #require(text.textStorage?.attribute(.link, at: index, effectiveRange: nil))
        #expect(text.delegate?.textView?(text, clickedOnLink: link, at: index) == true)

        #expect(model.inbox.files.selected?.path == "/home/owner/dev/app/notes.md")
        #expect(await InboxConversationTests.until {
            view.layoutSubtreeIfNeeded()
            return reader.frame.width < widthBefore - 300
        })
        #expect(model.destination == .inbox)
        #expect(model.inbox.selection == .conversation("w-1"))
        #expect(InboxRowProbe.frames["m-1"] != nil)
    }
}
#endif
