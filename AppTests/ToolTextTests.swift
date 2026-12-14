import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// Tool previews drawn as one selectable text: a diff's lines keep their colours and fill their
/// backgrounds edge to edge, a selection across lines copies their text, input fields and logs lay out
/// as the per-line views did, a folded group's image strip loads only the thumbnails in view, and the
/// stall record counts what the mounted items would draw.
@Suite(.serialized) @MainActor struct ToolTextTests {
    private static let diff = """
    --- a/Module.swift
    +++ b/Module.swift
    @@ -1,3 +1,3 @@
     let unchanged = 1 // a context line long enough to set the width of the whole diff surface here
    -let removed = 2
    +let added = 3
     let alsoUnchanged = 4
    """

    private func lightStyle() -> ToolTextStyle {
        var environment = EnvironmentValues()
        environment.colorScheme = .light
        return ToolTextStyle(environment: environment)
    }

    private static func row(_ id: String, _ detail: ToolCallDetail) -> TimelineRow {
        TimelineRow(id: id, turnId: nil, timestamp: nil,
                    item: .toolCall(callId: id, name: "tool", status: "completed", detail: detail, error: nil, agentMessage: nil),
                    isStreaming: false, isPending: false)
    }

    private static func lines(_ count: Int, prefix: String = "+") -> String {
        (0..<count).map { "\(prefix)line \($0)" }.joined(separator: "\n")
    }

    @Test func diffLinesCarryTheirColoursAndLineBackgrounds() {
        let style = lightStyle()
        let text = ToolText.diffText(Self.diff, lineLimit: nil, style: style)
        let string = text.string as NSString
        #expect(text.string == Self.diff)

        func attributes(_ line: String) -> (foreground: NSColor?, background: NSColor?, wholeLine: Bool) {
            let range = string.range(of: line)
            let foreground = text.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
            var run = NSRange(location: 0, length: 0)
            let background = text.attribute(.lineBackground, at: range.location, longestEffectiveRange: &run,
                                            in: NSRange(location: 0, length: string.length)) as? NSColor
            // The background covers the line and its newline, so the view fills the line fragment.
            let lineRange = string.lineRange(for: range)
            return (foreground, background, background == nil || NSEqualRanges(run, lineRange))
        }
        let added = attributes("+let added = 3")
        #expect(added.foreground == style.added)
        #expect(added.background == style.addedBackground)
        #expect(added.wholeLine)
        let removed = attributes("-let removed = 2")
        #expect(removed.foreground == style.removed)
        #expect(removed.background == style.removedBackground)
        #expect(removed.wholeLine)
        let context = attributes(" let alsoUnchanged = 4")
        #expect(context.foreground == style.foreground)
        #expect(context.background == nil)
        let hunk = attributes("@@ -1,3 +1,3 @@")
        #expect(hunk.foreground == style.muted)
        #expect(hunk.background == nil)
        for header in ["--- a/Module.swift", "+++ b/Module.swift"] {
            #expect(attributes(header).foreground == style.foreground)
            #expect(attributes(header).background == nil)
        }
    }

    @Test func diffKeepsItsLineLimitAndATrailingEmptyLine() {
        let style = lightStyle()
        let long = ToolText.diffText(Self.lines(450), lineLimit: 400, style: style)
        #expect(long.string.split(separator: "\n", omittingEmptySubsequences: false).count == 400)
        #expect(long.string.hasSuffix("+line 399"))
        let all = ToolText.diffText(Self.lines(450), lineLimit: nil, style: style)
        #expect(all.string.split(separator: "\n", omittingEmptySubsequences: false).count == 450)
        let trailing = ToolText.diffText("+a\n", lineLimit: 400, style: style)
        #expect(trailing.string == "+a\n ")
    }

    @Test func diffSizeIsItsWidestLineByItsLines() {
        let style = lightStyle()
        let built = ToolText.build(.diff(Self.diff, lineLimit: 400), style: style)
        guard case .whole(let size) = built.lines else { Issue.record("A diff keeps every line whole"); return }
        // Laid out at exactly that width, no line breaks and the height is the same.
        let layout = ReplyTextLayout()
        layout.setText(built.text)
        let used = layout.usedRect(width: size.width)
        #expect(ceil(used.height) == size.height)
        let storage = NSTextStorage(attributedString: built.text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: size.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        manager.ensureLayout(for: container)
        var fragments = 0
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, used, _, _, _ in
            fragments += 1
            #expect(used.maxX <= size.width - ToolText.diffMargin + 0.5)
        }
        #expect(fragments == 7)
    }

    @Test func mountedDiffFillsLineBackgroundsEdgeToEdgeAndCopiesAcrossLines() async throws {
        let root = DiffView(diff: Self.diff)
            .padding(10)
            .frame(width: 900, height: 300, alignment: .topLeading)
            .environment(\.colorScheme, .light)
            .background(Color.white)
        let window = offscreenWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 300), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        window.contentView = host
        host.frame = CGRect(x: 0, y: 0, width: 900, height: 300)
        // The text view is installed one main-queue turn after its host.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        repeat {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        } while (surfaces(host).first?.replyStorage.length ?? 0) == 0 && ContinuousClock.now < deadline
        let views = surfaces(host)
        #expect(views.count == 1)
        let view = try #require(views.first)
        let layout = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        layout.ensureLayout(for: container)
        #expect(view.drawsLineBackgrounds)
        #expect(view.isSelectable && !view.isEditable)
        #expect(ceil(layout.usedRect(for: container).height) <= view.bounds.height + 0.5)

        // Sample the right end of each line, past the end of the short lines' text.
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let string = view.replyStorage.string as NSString
        func pixel(onLine line: String, x: (CGRect) -> CGFloat) throws -> NSColor {
            let range = string.range(of: line)
            let glyph = layout.glyphIndexForCharacter(at: range.location)
            let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
            let point = view.convert(CGPoint(x: x(view.bounds), y: fragment.midY), to: host)
            let y = host.isFlipped ? point.y : host.bounds.height - point.y
            let color = try #require(bitmap.colorAt(x: Int(point.x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
            return color
        }
        let rightEnd = { (bounds: CGRect) in bounds.maxX - 3 }
        let beyond = { (bounds: CGRect) in bounds.maxX + 12 }
        let context = try pixel(onLine: " let alsoUnchanged", x: rightEnd)
        let added = try pixel(onLine: "+let added", x: rightEnd)
        let removed = try pixel(onLine: "-let removed", x: rightEnd)
        let pastAdded = try pixel(onLine: "+let added", x: beyond)
        try #require(bitmap.representation(using: .png, properties: [:]))
            .write(to: FileManager.default.temporaryDirectory.appendingPathComponent("paseo-diff-text.png"))
        print("DIFF pixels context=\(context) added=\(added) removed=\(removed) pastAdded=\(pastAdded)")
        // Green tints the added line and red the removed one, to the text view's right edge; past it the
        // surface is plain, as the context line is.
        #expect(context.redComponent - added.redComponent > 0.04)
        #expect(context.greenComponent - removed.greenComponent > 0.04)
        #expect(abs(pastAdded.redComponent - context.redComponent) < 0.02)
        #expect(abs(pastAdded.greenComponent - context.greenComponent) < 0.02)

        // A selection from the removed line into the added line copies both lines' text.
        let start = string.range(of: "-let removed").location
        let end = NSMaxRange(string.range(of: "+let added = 3"))
        window.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: start, length: end - start))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("tool-text-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        #expect(view.writeSelection(to: pasteboard, types: [.string]))
        #expect(pasteboard.string(forType: .string) == "-let removed = 2\n+let added = 3")
    }

    @Test func inputFieldsDrawAsOneTextWithMutedKeysAndCappedValues() throws {
        let style = lightStyle()
        let sentence = String(repeating: "The reader checks each module and records its result. ", count: 6)
        let fields: [String: JSONValue] = [
            "path": "App/Sources/UI/Theme.swift",
            "count": .number(3),
            "notes": .string((1...9).map { "note \($0)" }.joined(separator: "\n")),
            "prompt": .string(sentence),
        ]
        let text = ToolText.fieldsText(fields, style: style)
        let expected = "count\t3\nnotes\tnote 1\nnote 2\nnote 3\nnote 4\nnote 5\nnote 6…\n"
            + "path\tApp/Sources/UI/Theme.swift\nprompt\t" + sentence
        #expect(text.string == expected)

        let string = text.string as NSString
        let key = string.range(of: "path")
        #expect(text.attribute(.foregroundColor, at: key.location, effectiveRange: nil) as? NSColor == style.muted)
        let value = string.range(of: "App/Sources")
        #expect(text.attribute(.foregroundColor, at: value.location, effectiveRange: nil) as? NSColor == style.foreground)

        // A value's further lines start at the value column, where the tab puts its first line.
        let first = try #require(text.attribute(.paragraphStyle, at: key.location, effectiveRange: nil) as? NSParagraphStyle)
        let further = try #require(text.attribute(.paragraphStyle, at: string.range(of: "note 2").location,
                                                  effectiveRange: nil) as? NSParagraphStyle)
        let column = try #require(first.tabStops.first?.location)
        #expect(first.firstLineHeadIndent == 0 && first.headIndent == column)
        #expect(further.firstLineHeadIndent == column && further.headIndent == column)
        #expect(column == ceil(ToolText.widest(Array(fields.keys), font: style.font)) + 10)

        // The long value wraps at a narrow width, so the text is measured per width.
        let cache = ToolTextCache()
        let built = cache.text(.fields(fields), style: style)
        #expect(built.lines == .fitted)
        let narrow = cache.size(of: built.text, width: 260)
        let wide = cache.size(of: built.text, width: 4000)
        #expect(narrow.height > wide.height)
        #expect(cache.size(of: built.text, width: 260) == narrow)
    }

    @Test func fieldPreviewReusesLayoutWhenTheScrollbarLeavesRoom() {
        let cache = ToolTextCache()
        let text = cache.text(.fields(["command": "swift test", "target": "the selected modules"]), style: lightStyle()).text
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }

        // The scrollbar takes space without changing any line breaks.
        let wide = cache.size(of: text, width: 750)
        #expect(cache.size(of: text, width: 733) == CGSize(width: 733, height: wide.height))
        #expect(metrics.count(of: "toolTextMeasure") == 1)

        // A smaller window wraps the value. Widening it can join those lines again.
        let narrow = cache.size(of: text, width: 130)
        #expect(narrow.height > wide.height)
        let reference = ReplyTextLayout()
        reference.setText(text)
        #expect(cache.size(of: text, width: 160) == reference.size(width: 160))
        #expect(metrics.count(of: "toolTextMeasure") == 3)
    }

    @Test func subagentLogKeepsItsLatestLinesEachOnOneLine() {
        let style = lightStyle()
        let log = (1...50).map { "Read file \($0) " + String(repeating: "x", count: 300) }.joined(separator: "\n")
        let text = ToolText.logText(log, style: style)
        #expect(text.string.split(separator: "\n").count == ToolPreview.logLineLimit)
        #expect(text.string.hasPrefix("Read file 11 "))
        #expect(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == style.muted)
        let cache = ToolTextCache()
        let built = cache.text(.log(log), style: style)
        // Each line truncates at the width instead of wrapping: the height does not change with it.
        #expect(cache.size(of: built.text, width: 200).height == cache.size(of: built.text, width: 6000).height)
    }

    @Test func cacheBuildsOncePerContentAndAppearance() {
        let style = lightStyle()
        let cache = ToolTextCache()
        let first = cache.text(.diff(Self.diff, lineLimit: 400), style: style)
        #expect(cache.text(.diff(Self.diff, lineLimit: 400), style: style).text === first.text)
        #expect(cache.text(.diff(Self.diff, lineLimit: nil), style: style).text !== first.text)
        var dark = EnvironmentValues()
        dark.colorScheme = .dark
        let darkStyle = ToolTextStyle(environment: dark)
        #expect(darkStyle.appearance != style.appearance)
        #expect(cache.text(.diff(Self.diff, lineLimit: nil), style: darkStyle).text.string == Self.diff)
    }

    @Test func stallCountsReadTheExpandedToolPreviews() {
        let collapsedEdit = Self.row("b0", .edit(filePath: "B.swift", oldString: nil, newString: nil, unifiedDiff: Self.lines(10)))
        let collapsed = [collapsedEdit] + (1..<6).map { Self.row("b\($0)", .shell(command: "true", cwd: nil, output: nil, exitCode: 0)) }
        let fieldsTwo: JSONValue = ["input": ["a": "1", "b": "2"]]
        let items: [DisplayItem] = [
            .group(id: "g-a0", rows: [
                Self.row("a0", .edit(filePath: "A.swift", oldString: nil, newString: nil, unifiedDiff: Self.lines(500))),
                Self.row("a1", .edit(filePath: "A.swift", oldString: nil, newString: nil, unifiedDiff: Self.lines(3))),
                Self.row("a2", .unknown(["input": ["k1": "v", "k2": "v", "k3": "v", "k4": "v", "k5": "v"]])),
                TimelineRow(id: "a3", turnId: nil, timestamp: nil, item: .reasoning(text: "Thinking"), isStreaming: false, isPending: false),
            ]),
            .group(id: "g-b0", rows: collapsed),
            .row(Self.row("c0", .edit(filePath: "C.swift", oldString: "one\ntwo", newString: "one\ntwo\nthree", unifiedDiff: nil)), footer: false),
            .turnSummary(id: "turn-x", label: "Worked", hidden: [
                .group(id: "g-d0", rows: [Self.row("d0", .unknown(fieldsTwo)), Self.row("d1", .unknown(fieldsTwo))]),
            ]),
            .turnSummary(id: "turn-y", label: "Worked", hidden: [
                .group(id: "g-e0", rows: (0..<10).map { Self.row("e\($0)", .unknown(fieldsTwo)) }),
            ]),
        ]
        let full = ToolPreviewWindow(items: items, expanded: ["tools-b0": false, "turn-x": true],
                                     fullDetail: true, autoExpandReasoning: true).counts()
        #expect(full == ToolPreviewWindow.Counts(longestExpandedGroup: 4, diffLines: 400 + 3 + 5, inputFields: 5 + 4))

        // Folded tools count only where the reader opened them.
        let folded = ToolPreviewWindow(items: items, expanded: ["tools-a0": true], fullDetail: false,
                                       autoExpandReasoning: true).counts()
        #expect(folded == ToolPreviewWindow.Counts(longestExpandedGroup: 4, diffLines: 403, inputFields: 5))
    }

    /// A Markdown preview waiting for its preparation holds about its text's height: a line per newline or per
    /// 100 characters, and the preview's full 400 points for a long result.
    @Test func markdownPreviewHoldsAboutItsHeightUntilItDraws() {
        #expect(ToolMarkdownPreview.estimatedHeight("**done**") == 22)
        #expect(ToolMarkdownPreview.estimatedHeight("one\ntwo\nthree") == 66)
        #expect(ToolMarkdownPreview.estimatedHeight(String(repeating: "a", count: 250)) == 66)
        #expect(ToolMarkdownPreview.estimatedHeight((0..<380).map { "- item \($0)" }.joined(separator: "\n")) == 400)
    }

    /// The rows prepared ahead are the ones the items draw: rows of their own, and the rows of groups drawn
    /// expanded, including those in a folded turn the reader opened.
    @Test func rowsDrawnLeaveOutCollapsedGroups() {
        let output: JSONValue = ["output": "**done**"]
        let reply = TimelineRow(id: "r0", turnId: nil, timestamp: nil, item: .assistantMessage(text: "Done.", messageId: nil),
                                isStreaming: false, isPending: false)
        let items: [DisplayItem] = [
            .row(reply, footer: false),
            .group(id: "g-a0", rows: [Self.row("a0", .unknown(output)), Self.row("a1", .unknown(output))]),
            .group(id: "g-b0", rows: [Self.row("b0", .unknown(output))]),
            .row(Self.row("c0", .unknown(output)), footer: false),
            .turnSummary(id: "turn-x", label: "Worked", hidden: [.group(id: "g-d0", rows: [Self.row("d0", .unknown(output))])]),
            .turnSummary(id: "turn-y", label: "Worked", hidden: [.group(id: "g-e0", rows: [Self.row("e0", .unknown(output))])]),
        ]
        let full = ToolPreviewWindow(items: items, expanded: ["tools-b0": false, "turn-x": true],
                                     fullDetail: true, autoExpandReasoning: true)
        #expect(full.rowsDrawn().map(\.id) == ["r0", "a0", "a1", "c0", "d0"])
        let folded = ToolPreviewWindow(items: items, expanded: ["tools-a0": true], fullDetail: false, autoExpandReasoning: true)
        #expect(folded.rowsDrawn().map(\.id) == ["r0", "a0", "a1"])
    }

    /// A folded group keeps the images its reads showed in a strip that scrolls sideways. However many
    /// images the group read, the strip mounts and loads only the thumbnails within its width.
    @Test func imageStripLoadsOnlyTheThumbnailsInView() async throws {
        let count = 200
        let screenshot = try Self.screenshotPNG()
        let reads = ImageStripReads()
        let reader = HostFileReader { _ in
            await reads.read()
            return screenshot
        }
        let run = UUID().uuidString
        let rows = (0..<count).map { index in
            TimelineRow(id: "strip-\(run)-\(index)", turnId: nil, timestamp: nil,
                        item: .toolCall(callId: "strip-\(index)", name: "read", status: "completed",
                                        detail: .read(filePath: "/host/screenshot-\(index).png", content: nil),
                                        error: nil, agentMessage: nil),
                        isStreaming: false, isPending: false)
        }
        let window = offscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 300), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let before = try #require(SessionOpenPhases.footprintMB())
        var peak = before
        var longest = Duration.zero
        let clock = ContinuousClock()
        let view = NSHostingView(rootView: ReadImageStrip(rows: rows).environment(\.hostFileReader, reader).frame(width: 900))
        window.contentView = view

        // Lay out and draw until the loads settle, timing each main-thread step.
        var settled = 0
        var lastReads = -1
        for _ in 0..<150 {
            let step = clock.measure {
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
            }
            longest = max(longest, step)
            peak = max(peak, try #require(SessionOpenPhases.footprintMB()))
            try await Task.sleep(for: .milliseconds(20))
            let now = await reads.count
            settled = now == lastReads && now > 0 ? settled + 1 : 0
            lastReads = now
            if settled >= 10 { break }
        }
        let loaded = await reads.count
        print("STRIP images=\(count) loaded=\(loaded) hold=\(longest) footprint=\(before)..\(peak)")
        #expect(loaded > 0)
        #expect(loaded <= 12, "the strip loaded \(loaded) of \(count) thumbnails")
        #expect(longest < .milliseconds(500))
        #expect(peak - before < 150)
    }

    /// A screenshot-sized picture, as a read of a screen capture returns.
    private static func screenshotPNG() throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1440, pixelsHigh: 900, bitsPerSample: 8,
                                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                   bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: 1440, height: 900).fill()
        NSColor.white.setFill()
        NSRect(x: 120, y: 120, width: 700, height: 400).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    private func surfaces(_ root: NSView) -> [ReplyNativeTextView] {
        if let view = root as? ReplyNativeTextView { return [view] }
        return root.subviews.flatMap { surfaces($0) }
    }
}

private actor ImageStripReads {
    private(set) var count = 0
    func read() { count += 1 }
}
