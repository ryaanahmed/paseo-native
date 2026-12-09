import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// Tool previews drawn as one selectable text: a diff's lines keep their colours and fill their
/// backgrounds edge to edge, a selection across lines copies their text, input fields and logs lay out
/// as the per-line views did.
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

    private func surfaces(_ root: NSView) -> [ReplyNativeTextView] {
        if let view = root as? ReplyNativeTextView { return [view] }
        return root.subviews.flatMap { surfaces($0) }
    }
}
