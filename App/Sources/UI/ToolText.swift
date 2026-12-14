import PaseoKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Limits the timeline's tool previews share with what reads them, such as the stall record.
enum ToolPreview {
    /// The lines of an edit's diff a timeline preview draws. The tool-details panel draws them all.
    static let diffLineLimit = 400
    /// The lines of one unknown-tool input value a preview draws; a longer value ends in "…".
    static let fieldValueLineLimit = 6
    /// The latest lines of a subagent's log a preview draws.
    static let logLineLimit = 40
    /// The characters of a fetch result a preview draws as Markdown.
    static let fetchCharacterLimit = 4_000
    /// The characters of an unknown tool's output a preview draws as Markdown.
    static let outputCharacterLimit = 6_000

    /// The Markdown a tool call's preview draws: a fetch result, a plain-text result or an unknown
    /// tool's text output, capped as the preview caps it. The preview and its preparation off the main
    /// actor both read it here, so they agree on the text. nil when the preview draws no Markdown.
    static func markdown(_ detail: ToolCallDetail) -> String? {
        switch detail {
        case .fetch(_, let result): result.map { String($0.prefix(fetchCharacterLimit)) }
        case .plainText(_, let text, _): text
        case .unknown(let json): markdownOutput(json["output"])
        default: nil
        }
    }

    /// An unknown tool's output as Markdown: a string, or the text parts of an MCP content list.
    static func markdownOutput(_ output: JSONValue?) -> String? {
        if let text = output?.stringValue { return String(text.prefix(outputCharacterLimit)) }
        guard let parts = output?["content"]?.arrayValue?.compactMap({ $0["text"]?.stringValue }), !parts.isEmpty else {
            return nil
        }
        return String(parts.joined(separator: "\n").prefix(outputCharacterLimit))
    }
}

/// How a line of a unified diff is drawn: added and removed lines in their colours over a tint, the
/// hunk header muted, file headers and context lines in the text colour.
enum DiffLineKind {
    case added, removed, hunk, context

    init(_ line: Substring) {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { self = .added }
        else if line.hasPrefix("-") && !line.hasPrefix("---") { self = .removed }
        else if line.hasPrefix("@@") { self = .hunk }
        else { self = .context }
    }
}

/// An unknown tool's input value as a preview shows it: a string as it is, anything else as JSON.
enum ToolInputText {
    static func value(_ v: JSONValue) -> String {
        if let s = v.stringValue { return s }
        return pretty(v)
    }

    static func pretty(_ v: JSONValue) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(v)).flatMap { String(data: $0, encoding: .utf8) } ?? v.description
    }
}

/// What a tool text is built from. A row draws one of these, so a cache holds one at a time.
enum ToolTextSource: Equatable {
    /// An edit's unified diff, up to `lineLimit` lines.
    case diff(String, lineLimit: Int?)
    /// An unknown tool's input fields, by key.
    case fields([String: JSONValue])
    /// A subagent's log, one action per line.
    case log(String)
}

/// A tool preview's built text and the measurements it was asked for, kept by the timeline's render
/// cache per row so a group scrolled back into view builds and measures nothing. Holds one source:
/// new content or another appearance builds again and forgets the sizes.
@MainActor final class ToolTextCache {
    #if os(macOS)
    private var source: ToolTextSource?
    private var appearance = ""
    private var built: ToolText?
    /// The text laid out at the widths it was offered, for text whose lines break at the width.
    private var layout: ReplyTextLayout?
    private var usedRects: [CGFloat: CGRect] = [:]

    /// The text for `source` in `style`'s appearance, built when either changed.
    func text(_ source: ToolTextSource, style: ToolTextStyle) -> ToolText {
        if let built, source == self.source, style.appearance == appearance { return built }
        #if DEBUG
        let metrics = TimelineScrollMetrics.active
        let start = metrics?.start()
        defer { if let start { metrics?.record("toolText", since: start) } }
        #endif
        let text = ToolText.build(source, style: style)
        self.source = source
        appearance = style.appearance
        built = text
        layout = nil
        usedRects.removeAll(keepingCapacity: true)
        return text
    }

    /// The size of `text` at `width`, for text whose lines break at the width. The last four widths are
    /// kept, enough for SwiftUI's alternating proposals and a window being resized.
    func size(of text: NSAttributedString, width: CGFloat) -> CGSize {
        if built?.text !== text {
            layout = nil
            usedRects.removeAll(keepingCapacity: true)
        }
        if let used = usedRects[width] { return CGSize(width: width, height: ceil(used.height)) }

        // A vertical scrollbar narrows the preview after its first layout. Word-wrapped fields
        // keep their line breaks if every line still fits. A wider proposal can join lines.
        if case .fields = source {
            for (measuredWidth, used) in usedRects where width < measuredWidth && width >= ceil(used.maxX) {
                return CGSize(width: width, height: ceil(used.height))
            }
        }

        #if DEBUG
        let metrics = TimelineScrollMetrics.active
        let start = metrics?.start()
        defer { if let start { metrics?.record("toolTextMeasure", since: start) } }
        #endif
        let measuring: ReplyTextLayout
        if let layout, built?.text === text {
            measuring = layout
        } else {
            measuring = ReplyTextLayout()
            measuring.setText(text)
            if built?.text === text { layout = measuring }
        }
        let used = measuring.usedRect(width: width)
        if usedRects.count >= 4 { usedRects.removeAll(keepingCapacity: true) }
        usedRects[width] = used
        return CGSize(width: width, height: ceil(used.height))
    }
    #endif
}

#if os(macOS)
/// The font and colours tool text draws with in one appearance, resolved on the main actor from the
/// row's environment.
struct ToolTextStyle: @unchecked Sendable {
    /// Colour scheme, contrast and text size: what the style was resolved for.
    let appearance: String
    let font: NSFont
    let foreground: NSColor
    let muted: NSColor
    let added: NSColor
    let removed: NSColor
    let addedBackground: NSColor
    let removedBackground: NSColor

    @MainActor init(environment: EnvironmentValues) {
        appearance = Self.appearance(of: environment)
        font = AppFont.platform(size: Theme.code)
        foreground = ReplyPalette.resolve(Theme.foreground, in: environment)
        muted = ReplyPalette.resolve(Theme.muted, in: environment)
        added = ReplyPalette.resolve(Theme.diffAdd, in: environment)
        removed = ReplyPalette.resolve(Theme.diffRemove, in: environment)
        addedBackground = ReplyPalette.resolve(Theme.diffAdd.opacity(0.08), in: environment)
        removedBackground = ReplyPalette.resolve(Theme.diffRemove.opacity(0.08), in: environment)
    }

    @MainActor static func appearance(of environment: EnvironmentValues) -> String {
        ReplyPalette.appearance(of: environment) + "-\(Theme.code)"
    }

    /// One style per appearance, kept for the life of the app (an appearance changes rarely).
    @MainActor private static var styles: [String: ToolTextStyle] = [:]

    @MainActor static func current(for environment: EnvironmentValues) -> ToolTextStyle {
        let key = appearance(of: environment)
        if let style = styles[key] { return style }
        let style = ToolTextStyle(environment: environment)
        if styles.count >= 8 { styles.removeAll() }
        styles[key] = style
        return style
    }
}

/// A tool preview drawn as one attributed text in one selectable text view.
struct ToolText: @unchecked Sendable {
    enum Lines: Equatable {
        /// Every line stays whole and the text scrolls sideways (a diff); the size is the widest line by
        /// the height of all lines, whatever width is offered.
        case whole(CGSize)
        /// Lines break or truncate at the width offered; the height is measured per width.
        case fitted
    }

    let text: NSAttributedString
    let lines: Lines

    /// The left and right margin inside a diff's surface, filled by its line backgrounds.
    static let diffMargin: CGFloat = 8

    static func build(_ source: ToolTextSource, style: ToolTextStyle) -> ToolText {
        switch source {
        case .diff(let diff, let lineLimit):
            let text = diffText(diff, lineLimit: lineLimit, style: style)
            return ToolText(text: text, lines: .whole(naturalSize(text)))
        case .fields(let fields):
            return ToolText(text: fieldsText(fields, style: style), lines: .fitted)
        case .log(let log):
            return ToolText(text: logText(log, style: style), lines: .fitted)
        }
    }

    /// A diff's lines in the code font, each in its colour; added and removed lines carry a
    /// `.lineBackground` over the whole line, newline included, so the view fills the line edge to edge.
    static func diffText(_ diff: String, lineLimit: Int?, style: ToolTextStyle) -> NSAttributedString {
        var lines: [Substring]
        if let lineLimit {
            // Split only as far as the limit: the rest of a long diff stays one piece and is dropped.
            lines = diff.split(separator: "\n", maxSplits: lineLimit, omittingEmptySubsequences: false)
            if lines.count > lineLimit { lines.removeLast(lines.count - lineLimit) }
        } else {
            lines = diff.split(separator: "\n", omittingEmptySubsequences: false)
        }
        // An empty last line is drawn as a space, as the line-per-view preview did: TextKit gives a
        // trailing newline no line of its own.
        if lines.last?.isEmpty == true { lines[lines.count - 1] = " " }

        let paragraph = NSMutableParagraphStyle()
        paragraph.firstLineHeadIndent = diffMargin
        paragraph.headIndent = diffMargin
        paragraph.lineBreakMode = .byClipping
        let result = NSMutableAttributedString(string: lines.joined(separator: "\n"), attributes: [
            .font: style.font, .foregroundColor: style.foreground, .paragraphStyle: paragraph,
        ])

        // Colour each line by its kind. Locations are UTF-16 offsets, as NSString counts them.
        var location = 0
        for (index, line) in lines.enumerated() {
            let length = line.utf16.count
            let newline = index < lines.count - 1 ? 1 : 0
            let characters = NSRange(location: location, length: length)
            let wholeLine = NSRange(location: location, length: length + newline)
            switch DiffLineKind(line) {
            case .added:
                result.addAttribute(.foregroundColor, value: style.added, range: characters)
                result.addAttribute(.lineBackground, value: style.addedBackground, range: wholeLine)
            case .removed:
                result.addAttribute(.foregroundColor, value: style.removed, range: characters)
                result.addAttribute(.lineBackground, value: style.removedBackground, range: wholeLine)
            case .hunk:
                result.addAttribute(.foregroundColor, value: style.muted, range: characters)
            case .context:
                break
            }
            location += length + newline
        }
        return NSAttributedString(attributedString: result)
    }

    /// Laid out with no line breaking: the widest line plus the right margin, by every line's height.
    static func naturalSize(_ text: NSAttributedString) -> CGSize {
        let layout = ReplyTextLayout()
        layout.setText(text)
        let used = layout.usedRect(width: .greatestFiniteMagnitude)
        return CGSize(width: ceil(used.maxX) + diffMargin, height: ceil(used.height))
    }

    /// One field per paragraph, sorted by key: the key in the muted colour, a tab to the value column,
    /// and the value, whose wrapped lines and further lines start at the value column, as the key and
    /// value grid laid them out. A value keeps its first six lines; a longer one ends in "…".
    static func fieldsText(_ fields: [String: JSONValue], style: ToolTextStyle) -> NSAttributedString {
        let keys = fields.keys.sorted()
        let column = ceil(widest(keys, font: style.font)) + 10

        // Four paragraph styles: a field's first line or a further line of its value, with or without
        // the space under the field's last line.
        func paragraph(first: Bool, spaced: Bool) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.firstLineHeadIndent = first ? 0 : column
            style.headIndent = column
            style.tabStops = [NSTextTab(textAlignment: .left, location: column)]
            style.defaultTabInterval = 28
            style.paragraphSpacing = spaced ? 3 : 0
            style.lineBreakMode = .byWordWrapping
            return style
        }
        let styles = [[paragraph(first: false, spaced: false), paragraph(first: false, spaced: true)],
                      [paragraph(first: true, spaced: false), paragraph(first: true, spaced: true)]]

        let result = NSMutableAttributedString()
        for (index, key) in keys.enumerated() {
            let lastField = index == keys.count - 1
            var lines = ToolInputText.value(fields[key]!).split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count > ToolPreview.fieldValueLineLimit {
                lines.removeLast(lines.count - ToolPreview.fieldValueLineLimit)
                lines[lines.count - 1] += "…"
            }
            for (number, line) in lines.enumerated() {
                let lastLine = number == lines.count - 1
                let paragraph = styles[number == 0 ? 1 : 0][lastLine && !lastField ? 1 : 0]
                if number == 0 {
                    result.append(NSAttributedString(string: key + "\t", attributes: [
                        .font: style.font, .foregroundColor: style.muted, .paragraphStyle: paragraph,
                    ]))
                }
                let end = lastLine && lastField ? "" : "\n"
                result.append(NSAttributedString(string: String(line) + end, attributes: [
                    .font: style.font, .foregroundColor: style.foreground, .paragraphStyle: paragraph,
                ]))
            }
        }
        return NSAttributedString(attributedString: result)
    }

    /// The widest of `strings` in `font`. The code font is monospaced, so a line of printable ASCII is
    /// its length times one advance; any other line is measured.
    static func widest(_ strings: [String], font: NSFont) -> CGFloat {
        let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
        var widest: CGFloat = 0
        for string in strings {
            let ascii = string.utf8.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
            let width = ascii ? CGFloat(string.utf8.count) * advance
                : (string as NSString).size(withAttributes: [.font: font]).width
            widest = max(widest, width)
        }
        return widest
    }

    /// A subagent's latest log lines, muted, each truncated at the width with "…".
    static func logText(_ log: String, style: ToolTextStyle) -> NSAttributedString {
        let lines = log.split(separator: "\n").suffix(ToolPreview.logLineLimit)
        let spaced = NSMutableParagraphStyle()
        spaced.lineBreakMode = .byTruncatingTail
        spaced.paragraphSpacing = 1
        let last = NSMutableParagraphStyle()
        last.lineBreakMode = .byTruncatingTail
        let result = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            let isLast = index == lines.count - 1
            result.append(NSAttributedString(string: String(line) + (isLast ? "" : "\n"), attributes: [
                .font: style.font, .foregroundColor: style.muted, .paragraphStyle: isLast ? last : spaced,
            ]))
        }
        return NSAttributedString(attributedString: result)
    }
}

/// One tool text in the reply text view: selectable across lines, copied as plain text. A diff keeps
/// its natural size and its caller scrolls it sideways; other text is measured at the width offered.
struct ToolTextView: NSViewRepresentable {
    let text: ToolText
    let cache: ToolTextCache

    func makeCoordinator() -> ReplyTextCoordinator { ReplyTextCoordinator() }

    func makeNSView(context: Context) -> ReplyTextHostView {
        let host = ReplyTextHostView(coordinator: context.coordinator)
        host.drawsLineBackgrounds = true
        host.layoutInBackground = false
        return host
    }

    func updateNSView(_ host: ReplyTextHostView, context: Context) {
        host.update(ReplyDocument(text: text.text))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView host: ReplyTextHostView, context: Context) -> CGSize? {
        if case .whole(let size) = text.lines { return size }
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        return cache.size(of: text.text, width: width)
    }
}

/// A tool text that fits the width it is offered (input fields, a subagent log), from the row's
/// cache in the timeline or a cache of its own elsewhere.
struct ToolTextBlock: View {
    let source: ToolTextSource
    var cache: ToolTextCache?
    @State private var localCache = ToolTextCache()
    @Environment(\.self) private var environment

    var body: some View {
        let textCache = cache ?? localCache
        ToolTextView(text: textCache.text(source, style: ToolTextStyle.current(for: environment)), cache: textCache)
    }
}
#endif
