import AppKit
import Darwin
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

@Suite(.serialized) @MainActor struct MarkdownFilePreviewTests {
    @Test func selectsAndCopiesFromHeadingIntoCode() async throws {
        let text = """
        # Preview heading

        First paragraph.

        Second paragraph.

        - First item
        - Second item

        ```swift
        let value = 42
        print(value)
        ```
        """
        try await withPreview(text) { mount, host in
            showPreview(mount, host)
            let reply = try await settle(mount) { textViews(in: mount).first }
            #expect(textViews(in: mount).count == 1)
            let rendered = reply.string as NSString
            let heading = rendered.range(of: "Preview heading")
            let languageLabel = rendered.range(of: "swift\n")
            let code = rendered.range(of: "let value = 42")
            try #require(heading.location != NSNotFound && languageLabel.location != NSNotFound && code.location != NSNotFound)
            try #require(languageLabel.location > heading.location && NSMaxRange(languageLabel) == code.location)
            let range = NSRange(location: heading.location, length: NSMaxRange(code) - heading.location)
            let copied = try copy(range, in: reply, window: mount.window)
            // The language label belongs to the code block's copy control.
            let prose = rendered.substring(with: NSRange(location: heading.location, length: languageLabel.location - heading.location))
            #expect(copied == prose + rendered.substring(with: code))
            #expect(copied.hasPrefix("Preview heading\n\nFirst paragraph.\n\nSecond paragraph."))
            #expect(copied.contains("First item") && copied.contains("Second item"))
            #expect(copied.hasSuffix("let value = 42"))
        }
    }

    @Test func drawsTableAndCopiesSelectionAcrossIt() async throws {
        let text = """
        Above the table.

        | Name | Result |
        | --- | --- |
        | Check | Passed |

        Below the table.
        """
        try await withPreview(text) { mount, host in
            showPreview(mount, host)
            let table = try await settle(mount) { tableViews(in: mount.view).first { $0.geometry != nil } }
            let reply = try #require(table.superview as? ReplyNativeTextView)
            #expect(textViews(in: mount).count == 1)
            #expect(tableViews(in: mount.view).count == 1)
            let geometry = try #require(table.geometry)
            #expect(geometry.columns == 2 && geometry.rowEdges.count == 3)
            _ = try mount.png()
            #expect(table.lastDrawnRows == 0..<2)

            let rendered = reply.string as NSString
            let above = rendered.range(of: "the table.")
            let below = rendered.range(of: "Below the table")
            try #require(above.location != NSNotFound && below.location != NSNotFound && below.location > above.location)
            let range = NSRange(location: above.location, length: NSMaxRange(below) - above.location)
            let copied = try copy(range, in: reply, window: mount.window)
            #expect(table.coveredByTextSelection)
            #expect(copied == """
            the table.

            | Name | Result |
            | --- | --- |
            | Check | Passed |

            Below the table
            """)
        }
    }

    @Test func openingPlanPreparesMarkdownBeforeRendering() async throws {
        try await withPreview(Self.planDocument(minimumBytes: 60_000)) { mount, host in
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            defer { TimelineScrollMetrics.active = nil }
            showPreview(mount, host)
            _ = try await settle(mount) { textViews(in: mount).first }
            await mount.layout()
            #expect(textViews(in: mount).count == 1)
            #expect(metrics.count(of: "markdown") == 0)
            #expect(metrics.count(of: "document") == 0)
            let preview = try #require(InboxKeyboardTests.find(NSScrollView.self, in: mount.view))
            let viewCount = allViews(in: preview).count
            print("MARKDOWN_PREVIEW_VIEWS \(viewCount)")
            #expect(viewCount < 100)
        }
    }

    @Test func metadataRefreshPreservesScrollAndUnchangedSelection() async throws {
        let original = Self.planDocument(minimumBytes: 15_000)
        try await withFile(original) { mount, host, daemon in
            let viewer = FileViewerStore()
            let source = source(for: host)
            mount.show(FileViewer(host: host, cwd: source.cwd, path: source.path, viewer: viewer))
            let reply = try await settle(mount) { textViews(in: mount).first }
            let scroll = try #require(reply.enclosingScrollView)
            let selection = (reply.string as NSString).range(of: "Section 3")
            try #require(selection.location != NSNotFound)
            reply.setSelectedRange(selection)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 460))
            scroll.reflectScrolledClipView(scroll.contentView)
            let position = scroll.contentView.bounds.origin.y
            try #require(position > 0)

            // A same-size rewrite must be detected by its modified time.
            let revised = original.replacingOccurrences(of: "Plan document", with: "Next document")
            await daemon.changeFile(revised, modifiedAt: "2026-12-03T15:00:00.125Z")
            viewer.setFocused(true, source: source)
            _ = try await settle(mount) { reply.string.hasPrefix("Next document") ? true : nil }
            await mount.layout()
            #expect(abs(scroll.contentView.bounds.origin.y - position) < 1)
            #expect(reply.selectedRange() == selection)

            // This rewrite changes the selected text and the size, keeping the last modified time.
            let changed = revised.replacingOccurrences(of: "Section 3\n", with: "Updated 3\n") + "\nMore text."
            await daemon.changeFile(changed)
            _ = try await settle(mount) { reply.string.contains("More text.") ? true : nil }
            await mount.layout()
            #expect(abs(scroll.contentView.bounds.origin.y - position) < 1)
            #expect(reply.selectedRange().length == 0)
            #expect(await daemon.fileReads == 3)
        }
    }

    @Test func unchangedFocusedFileOnlyListsMetadataAndHiddenFileStops() async throws {
        try await withFile("# A document") { mount, host, daemon in
            let viewer = FileViewerStore()
            let source = source(for: host)
            let cache = FileViewerCache()
            mount.show(FileViewer(host: host, cwd: source.cwd, path: source.path, viewer: viewer)
                .environment(\.fileViewerCache, cache))
            _ = try await settle(mount) { viewer.content }
            #expect(await daemon.fileLists == 0)
            viewer.setFocused(true, source: source)
            try await waitForLists(2, on: daemon)
            #expect(await daemon.fileReads == 1)

            mount.show(EmptyView())
            await mount.layout()
            try await Task.sleep(for: .milliseconds(2100))
            #expect(await daemon.fileLists == 2)
            #expect(await daemon.fileReads == 1)

            mount.show(FileViewer(host: host, cwd: source.cwd, path: source.path)
                .environment(\.fileViewerCache, cache))
            _ = try await settle(mount) { textViews(in: mount).first }
            viewer.setFocused(true, source: source)
            try await waitForLists(3, on: daemon)
            #expect(await daemon.fileReads == 1)
        }
    }

    @Test func slowCheckSkipsTicksAndManualRefreshReadsUnconditionally() async throws {
        try await withFile("# A document") { mount, host, daemon in
            let viewer = FileViewerStore()
            let source = source(for: host)
            mount.show(FileViewer(host: host, cwd: source.cwd, path: source.path, viewer: viewer))
            _ = try await settle(mount) { viewer.content }
            await daemon.holdFileList()
            viewer.setFocused(true, source: source)
            try await waitForLists(1, on: daemon)
            viewer.request(.reload, source: source)
            try await Task.sleep(for: .milliseconds(2100))
            #expect(await daemon.fileLists == 1)
            #expect(await daemon.fileReads == 1)

            await daemon.changeFile("# B document")
            try await daemon.releaseFileList()
            _ = try await settle(mount) { viewer.text == "# B document" ? true : nil }
            viewer.setFocused(false, source: source)
            #expect(await daemon.fileReads == 2)
            #expect(await daemon.fileLists == 1)
        }
    }

    private func source(for host: HostStore) -> FileViewerStore.Source {
        .init(host: host, cwd: "/fixture", path: "plan.md", palette: ReplyPalette.current(for: EnvironmentValues()))
    }

    private func waitForLists(_ count: Int, on daemon: DailyUseDaemon) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while await daemon.fileLists < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await daemon.fileLists == count)
    }

    @Test func openingLargestFixtureMeasuresMainThreadCPU() async throws {
        let text = Self.planDocument(minimumBytes: 220_000)
        try await withPreview(text) { mount, host in
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            showPreview(mount, host)
            let scroll: NSScrollView = try await settle(mount) {
                guard let scroll = InboxKeyboardTests.find(NSScrollView.self, in: mount.view),
                      (scroll.documentView?.frame.height ?? 0) > 10_000 else { return nil }
                return scroll
            }
            await mount.layout()
            let cpuMS = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000
            print("MARKDOWN_PREVIEW_OPEN bytes=\(text.utf8.count) mainThreadCPU=\(cpuMS)ms "
                  + "viewportWidth=\(scroll.contentSize.width) documentHeight=\(scroll.documentView?.frame.height ?? 0)")
        }
    }

    private func showPreview(_ mount: TableTestMount, _ host: HostStore) {
        mount.show(FileViewer(host: host, cwd: "/fixture", path: "plan.md"))
    }

    private func withPreview(_ text: String, _ test: (TableTestMount, HostStore) async throws -> Void) async throws {
        try await withFile(text) { mount, host, _ in try await test(mount, host) }
    }

    private func withFile(_ text: String, _ test: (TableTestMount, HostStore, DailyUseDaemon) async throws -> Void) async throws {
        let daemon = try DailyUseDaemon(id: "preview-test", historySize: 0, fileText: text)
        let host = HostStore(offer: .direct(serverId: daemon.id, endpoint: "localhost:1", useTls: false, password: nil),
                             label: daemon.id, clientId: "preview-test", appVersion: "test")
        host.openConnection = { _, hello in
            let connection = DaemonConnection(channel: daemon)
            try await connection.handshake(hello: hello, expectedServerId: daemon.id)
            return connection
        }
        host.start()
        defer { host.stop() }
        let mount = TableTestMount(width: 900, height: 800)
        defer { mount.close() }
        _ = try await settle(mount) { host.agents["agent-0"] }
        try await test(mount, host, daemon)
    }

    private func settle<T>(_ mount: TableTestMount, until ready: () -> T?) async throws -> T {
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            await mount.layout(passes: 1)
            if let value = ready() { return value }
        } while ContinuousClock.now < deadline
        return try #require(ready())
    }

    private func textViews(in mount: TableTestMount) -> [ReplyNativeTextView] {
        allViews(in: mount.view).compactMap { $0 as? ReplyNativeTextView }
    }

    private func allViews(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allViews(in: $0) }
    }

    private func copy(_ range: NSRange, in reply: NSTextView, window: NSWindow) throws -> String {
        try #require(reply.isSelectable && !reply.isEditable)
        try #require(window.makeFirstResponder(reply))
        reply.setSelectedRange(range)
        #expect(reply.selectedRange() == range)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        try #require(reply.writeSelection(to: pasteboard, types: reply.writablePasteboardTypes))
        let richText = pasteboard.data(forType: .rtf).flatMap { NSAttributedString(rtf: $0, documentAttributes: nil)?.string }
        return try #require(pasteboard.string(forType: .string) ?? richText)
    }

    private static func planDocument(minimumBytes: Int) -> String {
        var document = "# Plan document\n"
        var section = 0
        while document.utf8.count < minimumBytes {
            section += 1
            document += """


            ## Section \(section)

            The reader keeps **one cursor per file** and moves it when page \(section) arrives. It reads `Sources/Module.swift` and the [design note](https://example.com/notes) before continuing.

            The next page can be shorter than the requested size. Keep each step small so the reader can verify the result.

            - Verify the file name and cursor in the response.
            - Record the number of rows before opening the next page.
            - Retain the last cursor if the daemon closes the connection.

            """
            if section.isMultiple(of: 3) {
                document += """


                ```swift
                let page = try await reader.nextPage()
                print(page.count)
                ```
                """
            }
        }
        return document
    }
}
