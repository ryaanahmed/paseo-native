import PaseoKit
import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 每个连续文字区只有一个原生文本容器；媒体保留原有独立交互。
struct ReplyTextSection: Identifiable {
    let id: Int
    var blocks: [MarkdownBlock]
    var isText: Bool

    static func split(_ blocks: [MarkdownBlock]) -> [Self] {
        var result: [Self] = []
        for (index, block) in blocks.enumerated() {
            let isText: Bool
            switch block {
            case .heading, .paragraph, .list, .quote, .rule, .code: isText = true
            default: isText = false
            }
            if isText, result.last?.isText == true { result[result.count - 1].blocks.append(block) }
            else { result.append(Self(id: index, blocks: [block], isText: isText)) }
        }
        return result
    }
}

struct ReplySelectionPreference: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

struct ReplyTextView: View {
    let blocks: [MarkdownBlock]
    /// The section's index in its reply, which names its document in the row's render cache entry.
    var section = 0
    @Environment(\.findQuery) private var query
    @Environment(\.self) private var environment
    @Environment(\.openURL) private var openURL
    @Environment(\.linkActions) private var links
    @Environment(\.timelineRenderRow) private var renderRow
    @State private var cache = ReplyDocumentCache()
    @State private var selecting = false

    var body: some View {
        // A timeline reply keeps its document and measured sizes in the session's render cache, so
        // they outlive this view when the lazy stack lets the row go.
        let entry = renderRow?.entry
        let documents = entry?.documents(section: section) ?? cache
        let _ = notePalette()
        NativeReplyText(document: documents.document(blocks, query: query, environment: environment),
                        sizes: entry?.sizes(section: section),
                        openLink: { openURL($0) }, openInApp: links?.openInApp, selectionChanged: { selecting = $0 })
            .preference(key: ReplySelectionPreference.self, value: selecting)
    }

    /// Replies that arrive later are built ahead in the appearance the rows draw in.
    private func notePalette() {
        guard let renderCache = renderRow?.cache, query.isEmpty else { return }
        renderCache.palette = ReplyPalette.current(for: environment)
    }
}

/// Sendable: its text is an immutable copy, made when the document is built.
struct ReplyDocument: @unchecked Sendable {
    struct Code: Equatable {
        var range: NSRange
        let text: String
    }
    let text: NSAttributedString
    var codes: [Code] = []
}

/// The fonts and colours reply text uses in one appearance, resolved on the main actor from a row's
/// environment. A document built from a palette needs no environment, so it can be built on any
/// thread; one built on the main actor and one built elsewhere are the same.
struct ReplyPalette: @unchecked Sendable {
    struct FontKey: Hashable {
        let size: CGFloat
        let semibold: Bool
        let italic: Bool
    }

    /// Colour scheme, contrast and text size: what the palette was resolved for.
    let appearance: String
    private let colors: [Color: PlatformColor]
    private let fonts: [FontKey: PlatformFont]

    /// The colours reply text draws with: the theme's text colours and the syntax colours.
    private static let knownColors: [Color] = [
        Theme.foreground, Theme.muted, Theme.surface2, Theme.accentBright,
        Theme.border, Theme.accent, Theme.textSelection, Theme.dotWarning,
        SyntaxHighlight.keyword, SyntaxHighlight.string, SyntaxHighlight.comment, SyntaxHighlight.number, SyntaxHighlight.type,
    ]

    /// The sizes reply text sets: body text, the four heading steps, code, and the code-block label.
    private static var knownSizes: [CGFloat] {
        [Theme.content, Theme.content + 1.5, Theme.content + 3, Theme.content + 4.5, Theme.code, 11]
    }

    static func appearance(of environment: EnvironmentValues) -> String {
        "\(environment.colorScheme)-\(environment.colorSchemeContrast)-\(Theme.content)"
    }

    @MainActor init(environment: EnvironmentValues) {
        appearance = Self.appearance(of: environment)
        var colors: [Color: PlatformColor] = [:]
        for color in Self.knownColors { colors[color] = Self.resolve(color, in: environment) }
        self.colors = colors
        var fonts: [FontKey: PlatformFont] = [:]
        for size in Self.knownSizes {
            for semibold in [false, true] {
                let upright = AppFont.platform(size: size, weight: semibold ? .semibold : .regular)
                fonts[FontKey(size: size, semibold: semibold, italic: false)] = upright
                fonts[FontKey(size: size, semibold: semibold, italic: true)] = Self.italic(upright)
            }
        }
        self.fonts = fonts
    }

    func color(_ color: Color) -> PlatformColor? { colors[color] }

    func font(_ key: FontKey) -> PlatformFont? { fonts[key] }

    /// A font the palette does not hold, looked up as the palette looks up its own.
    @MainActor static func lookUp(_ key: FontKey) -> PlatformFont {
        let upright = AppFont.platform(size: key.size, weight: key.semibold ? .semibold : .regular)
        return key.italic ? italic(upright) : upright
    }

    @MainActor static func resolve(_ value: Color, in environment: EnvironmentValues) -> PlatformColor {
        #if os(macOS)
        NSColor(cgColor: value.resolve(in: environment).cgColor) ?? .labelColor
        #else
        UIColor(cgColor: value.resolve(in: environment).cgColor)
        #endif
    }

    @MainActor private static func italic(_ font: PlatformFont) -> PlatformFont {
        #if os(macOS)
        NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        #else
        font.fontDescriptor.withSymbolicTraits(.traitItalic).map { UIFont(descriptor: $0, size: font.pointSize) } ?? font
        #endif
    }

    /// One palette per appearance, kept for the life of the app (an appearance changes rarely).
    @MainActor private static var palettes: [String: ReplyPalette] = [:]

    @MainActor static func current(for environment: EnvironmentValues) -> ReplyPalette {
        let key = appearance(of: environment)
        if let palette = palettes[key] { return palette }
        let palette = ReplyPalette(environment: environment)
        if palettes.count >= 8 { palettes.removeAll() }
        palettes[key] = palette
        return palette
    }
}

/// Builds a reply's attributed text from its blocks. It touches no view or main-actor state, so a
/// reply that arrives can be built off the main actor before its row is drawn.
enum ReplyDocumentBuilder {
    /// `color` and `font` resolve what the palette lacks (the find highlight); a nil answer fails the
    /// build. `pieces` keeps the attributed text of each paragraph between builds, so a streamed
    /// reply converts only what changed. `highlightCode` colours a code block by its index.
    static func build(_ blocks: [MarkdownBlock], query: String,
                      color resolveColor: (Color) -> PlatformColor?,
                      font resolveFont: (ReplyPalette.FontKey) -> PlatformFont?,
                      pieces: inout [String: NSAttributedString], used: inout Set<String>,
                      highlightCode: (_ index: Int, _ code: String, _ language: String) -> AttributedString) -> ReplyDocument? {
        let result = NSMutableAttributedString(string: "")
        var codes: [ReplyDocument.Code] = []
        var failed = false
        func color(_ value: Color) -> PlatformColor {
            if let resolved = resolveColor(value) { return resolved }
            failed = true
            return PlatformColor.black
        }
        func append(_ source: String, size: CGFloat = Theme.content, bold: Bool = false,
                    indent: CGFloat = 0, first: CGFloat? = nil, muted: Bool = false, literal: Bool = false,
                    code: AttributedString? = nil) {
            let key = "\(size)|\(bold)|\(indent)|\(first ?? indent)|\(muted)|\(literal)|\(source)"
            used.insert(key)
            if code == nil, let cached = pieces[key] { result.append(cached); return }
            var parsed = code ?? (literal ? AttributedString(source) : InlineMarkdown.parse(source))
            if !literal { FileLink.annotate(&parsed) }
            highlight(&parsed, query)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = MarkdownView.lineSpacing
            paragraph.headIndent = indent
            paragraph.firstLineHeadIndent = first ?? indent
            paragraph.tailIndent = indent > 0 ? -10 : 0
            paragraph.lineBreakMode = .byWordWrapping
            let text = NSMutableAttributedString(string: "")
            for run in parsed.runs {
                let intent = run.inlinePresentationIntent ?? []
                let mono = literal || intent.contains(.code)
                // One face for prose and code, as in Zed; inline code keeps its background.
                let key = ReplyPalette.FontKey(size: literal ? Theme.code : size,
                                               semibold: !mono && (bold || intent.contains(.stronglyEmphasized)),
                                               italic: intent.contains(.emphasized))
                guard let font = resolveFont(key) else { failed = true; return }
                var attributes: [NSAttributedString.Key: Any] = [
                    .font: font, .foregroundColor: color(run.foregroundColor ?? (muted ? Theme.muted : Theme.foreground)),
                    .paragraphStyle: paragraph
                ]
                if let background = run.backgroundColor { attributes[.backgroundColor] = color(background) }
                else if intent.contains(.code) { attributes[.backgroundColor] = color(Theme.surface2) }
                if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if let link = run.link {
                    attributes[.link] = link
                    attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    attributes[.foregroundColor] = color(Theme.accentBright)
                }
                text.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
            }
            if code == nil { pieces[key] = text }
            result.append(text)
        }
        for (index, block) in blocks.enumerated() {
            // 分隔符不占文字行，跨段复制时也不混入装饰字符。
            if case .rule = block { continue }
            if result.length > 0 { append("\n\n") }
            switch block {
            case .heading(let level, let text): append(text, size: Theme.content + CGFloat(max(0, 4 - level)) * 1.5, bold: true)
            case .paragraph(let text): append(text)
            case .quote(let text): append(text, indent: 10, muted: true)
            case .list(let items):
                for (i, item) in items.enumerated() {
                    if i > 0 { append("\n") }
                    let offset = CGFloat(item.indent) * 14
                    append(item.marker + "  " + item.text, indent: offset + 20, first: offset)
                }
            case .code(let language, let code):
                let start = result.length
                // 标题行给复制按钮留出位置；代码在阅读列内换行，不引入嵌套滚动。
                append((language ?? "") + "\n", size: 11, indent: 10, muted: true)
                append(code, indent: 10, literal: true, code: highlightCode(index, code, language ?? ""))
                codes.append(.init(range: NSRange(location: start, length: result.length - start), text: code))
            default: break
            }
            if failed { return nil }
        }
        if failed { return nil }
        return ReplyDocument(text: NSAttributedString(attributedString: result), codes: codes)
    }

    /// A document for a reply that has just arrived, with no find query. nil when it uses a colour
    /// or a size the palette does not hold; its row then builds it on the main actor when drawn.
    static func prepared(_ blocks: [MarkdownBlock], palette: ReplyPalette) -> ReplyDocument? {
        var pieces: [String: NSAttributedString] = [:]
        var used = Set<String>()
        return build(blocks, query: "", color: palette.color, font: palette.font, pieces: &pieces, used: &used) { _, code, language in
            var cache = CodeHighlightCache()
            return cache.highlight(code, language: language)
        }
    }
}

/// 复用已闭合块和代码着色；不因新 token 重新解析整条回复的行内 Markdown。
@MainActor final class ReplyDocumentCache {
    private var pieces: [String: NSAttributedString] = [:]
    private var codeCaches: [Int: CodeHighlightCache] = [:]
    private var appearance: String = ""
    private var previousBlocks: [MarkdownBlock] = []
    private var previousDocument: ReplyDocument?

    /// What a document is built for: the palette's appearance and the find query.
    private static func key(_ palette: ReplyPalette, _ query: String) -> String { palette.appearance + "-" + query }

    func document(_ blocks: [MarkdownBlock], query: String, environment: EnvironmentValues) -> ReplyDocument {
        let palette = ReplyPalette.current(for: environment)
        let appearance = Self.key(palette, query)
        if appearance == self.appearance {
            // Updating the timeline environment can revisit every reply while only the tail text changed.
            if let previousDocument, previousBlocks == blocks { return previousDocument }
        } else {
            pieces.removeAll(keepingCapacity: true)
            self.appearance = appearance
        }

        #if DEBUG
        let metrics = TimelineScrollMetrics.active
        let start = metrics?.start()
        defer { if let start { metrics?.record("document", since: start) } }
        #endif
        var used = Set<String>()
        var usedCodes = Set<Int>()
        let resolve = { (value: Color) -> PlatformColor? in palette.color(value) ?? ReplyPalette.resolve(value, in: environment) }
        let font = { (key: ReplyPalette.FontKey) -> PlatformFont? in palette.font(key) ?? ReplyPalette.lookUp(key) }
        let document = ReplyDocumentBuilder.build(blocks, query: query, color: resolve, font: font,
                                                  pieces: &pieces, used: &used) { index, code, language in
            usedCodes.insert(index)
            var cache = codeCaches[index] ?? CodeHighlightCache()
            let highlighted = cache.highlight(code, language: language)
            codeCaches[index] = cache
            return highlighted
        } ?? ReplyDocument(text: NSAttributedString(string: ""))
        pieces = pieces.filter { used.contains($0.key) }
        codeCaches = codeCaches.filter { usedCodes.contains($0.key) }
        previousBlocks = blocks
        previousDocument = document
        return document
    }

    /// Takes a document built off the main actor for these blocks, with no find query, unless this
    /// cache already holds one for them.
    func install(_ document: ReplyDocument, blocks: [MarkdownBlock], palette: ReplyPalette) {
        let appearance = Self.key(palette, "")
        if appearance == self.appearance, previousDocument != nil, previousBlocks == blocks { return }
        pieces.removeAll(keepingCapacity: true)
        codeCaches.removeAll(keepingCapacity: true)
        self.appearance = appearance
        previousBlocks = blocks
        previousDocument = document
    }
}

/// The measured sizes of one reply section's document, at up to four widths. A different document
/// (new text, appearance or query) starts over.
@MainActor final class ReplyTextSizes {
    private var text: NSAttributedString?
    private var sizes: [CGFloat: CGSize] = [:]
    /// The session's render cache, told the width replies are laid out at so arriving replies can be
    /// measured at it ahead of time.
    weak var cache: TimelineRenderCache?

    func size(of text: NSAttributedString, width: CGFloat) -> CGSize? {
        text === self.text ? sizes[width] : nil
    }

    func store(_ size: CGSize, of text: NSAttributedString, width: CGFloat) {
        if text !== self.text {
            self.text = text
            sizes.removeAll(keepingCapacity: true)
        }
        if sizes.count >= 4 { sizes.removeAll(keepingCapacity: true) }
        sizes[width] = size
        cache?.replyWidth = width
    }
}

#if os(macOS)
/// TextKit 1 lays out attributed text the way a reply's text view does: no line fragment padding,
/// unlimited height. A text storage and layout manager that no view uses can run on any thread.
/// macOS only: the iOS reply text measures itself.
final class ReplyTextLayout {
    private let storage = NSTextStorage()
    private let layout = NSLayoutManager()
    private let container = NSTextContainer(size: .zero)

    init() {
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
    }

    func setText(_ text: NSAttributedString) { storage.setAttributedString(text) }

    /// Replaces the characters from `location` to the end with the same range of `text`, so TextKit
    /// lays out again only the lines from the edit onward.
    func replaceTail(from location: Int, with text: NSAttributedString) {
        ReplyTextEdit.replaceTail(of: storage, from: location, with: text)
    }

    func size(width: CGFloat) -> CGSize {
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }
}
#endif

/// How a reply's text storage follows a new document: only the characters after the part the old and
/// new documents share are replaced, so a streamed append lays out the lines it changed and not the
/// whole reply.
enum ReplyTextEdit {
    /// The length of the leading part of `old` and `new` that is equal in characters and attributes.
    /// Attributes count because a find highlight or link styling can change text the append did not
    /// touch. It reads both texts once from the start: a plain comparison of characters and of a few
    /// attribute runs, far cheaper than laying the text out again.
    static func commonPrefix(_ old: NSAttributedString, _ new: NSAttributedString) -> Int {
        let oldString = old.string as NSString
        let newString = new.string as NSString
        let limit = min(oldString.length, newString.length)

        // Equal characters, compared a chunk of UTF-16 units at a time.
        var prefix = 0
        let chunk = 1024
        var oldUnits = [unichar](repeating: 0, count: chunk)
        var newUnits = [unichar](repeating: 0, count: chunk)
        while prefix < limit {
            let count = min(chunk, limit - prefix)
            let range = NSRange(location: prefix, length: count)
            oldString.getCharacters(&oldUnits, range: range)
            newString.getCharacters(&newUnits, range: range)
            var same = 0
            while same < count, oldUnits[same] == newUnits[same] { same += 1 }
            prefix += same
            if same < count { break }
        }

        // Never split a character made of several units: an emoji sequence that grows is replaced whole.
        if prefix < oldString.length { prefix = min(prefix, oldString.rangeOfComposedCharacterSequence(at: prefix).location) }
        if prefix < newString.length { prefix = min(prefix, newString.rangeOfComposedCharacterSequence(at: prefix).location) }

        // Equal attributes over those characters. Attributes are constant inside a run, so the first
        // difference is at the start of a run of one text or the other.
        var location = 0
        while location < prefix {
            var oldRun = NSRange(location: 0, length: 0)
            var newRun = NSRange(location: 0, length: 0)
            let oldAttributes = old.attributes(at: location, effectiveRange: &oldRun) as NSDictionary
            let newAttributes = new.attributes(at: location, effectiveRange: &newRun) as NSDictionary
            if !oldAttributes.isEqual(newAttributes) { return location }
            location = min(NSMaxRange(oldRun), NSMaxRange(newRun))
        }
        return prefix
    }

    /// Replaces `storage` from `location` to its end with `text` from `location` to its end. The
    /// storage's first `location` characters must already match `text`.
    static func replaceTail(of storage: NSTextStorage, from location: Int, with text: NSAttributedString) {
        let tail = text.attributedSubstring(from: NSRange(location: location, length: text.length - location))
        storage.replaceCharacters(in: NSRange(location: location, length: storage.length - location), with: tail)
    }
}

/// 选中期间暂存最新内容，避免未闭合 Markdown 或服务端定稿改变选区对应的文字。
@MainActor final class ReplyTextCoordinator: NSObject {
    var openLink: (URL) -> Void = { _ in }
    var selectionChanged: (Bool) -> Void = { _ in }
    var pending: ReplyDocument?
    var applying = false
    var selecting = false
    weak var view: ReplyNativeTextView?
    private var appliedText: NSAttributedString?

    func update(_ document: ReplyDocument) {
        guard let view else { return }
        if view.replySelectedRange.length > 0 { pending = document; return }
        pending = nil
        // TextKit normalizes attributes in its storage, so the new document is compared with the
        // original of the one applied last, not with the storage.
        let prefix: Int
        if let appliedText {
            prefix = appliedText === document.text ? appliedText.length : ReplyTextEdit.commonPrefix(appliedText, document.text)
            let sameText = prefix == appliedText.length && prefix == document.text.length
            if sameText, view.codes == document.codes { return }
        } else {
            prefix = 0
        }
        appliedText = document.text.copy() as? NSAttributedString
        applying = true
        // The storage holds the applied text, so its first `prefix` characters already match.
        ReplyTextEdit.replaceTail(of: view.replyStorage, from: prefix, with: document.text)
        view.replySelectedRange = NSRange(location: 0, length: 0)
        if view.codes != document.codes { view.codes = document.codes }
        view.invalidateReplyLayout()
        applying = false
    }

    func changed() {
        guard !applying, let view else { return }
        let active = view.replySelectedRange.length > 0
        if active != selecting {
            selecting = active
            // 不在 Representable 更新/拆卸的布局回调里同步修改 SwiftUI 状态。
            let callback = selectionChanged
            Task { @MainActor in callback(active) }
        }
        if !active, let pending { update(pending) }
    }
}

#if os(macOS)
struct NativeReplyText: NSViewRepresentable {
    let document: ReplyDocument
    /// Sizes measured for this document, kept by the session's render cache; nil outside a timeline.
    var sizes: ReplyTextSizes? = nil
    let openLink: (URL) -> Void
    let openInApp: ((URL) -> Void)?
    let selectionChanged: (Bool) -> Void
    func makeCoordinator() -> ReplyTextCoordinator { ReplyTextCoordinator() }
    func makeNSView(context: Context) -> ReplyTextHostView {
        ReplyTextHostView(coordinator: context.coordinator)
    }
    func updateNSView(_ host: ReplyTextHostView, context: Context) {
        context.coordinator.openLink = openLink
        context.coordinator.selectionChanged = selectionChanged
        host.openInApp = openInApp
        host.update(document)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView host: ReplyTextHostView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        // While a selection holds back a new document, the view shows the old one: measure that.
        guard let sizes, context.coordinator.pending == nil else { return host.replySize(for: width) }
        if let size = sizes.size(of: document.text, width: width) { return size }
        let size = host.replySize(for: width)
        sizes.store(size, of: document.text, width: width)
        return size
    }
}

/// 创建只读 NSTextView 会同步激活当前输入法并运行嵌套 RunLoop。
/// 必须等 SwiftUI 的 make/update/layout 事务返回后再创建，避免重入布局图。
final class ReplyTextHostView: NSView {
    let coordinator: ReplyTextCoordinator
    private var document: ReplyDocument?
    private var measurement: ReplyTextMeasurement? = ReplyTextMeasurement()
    var openInApp: ((URL) -> Void)? { didSet { coordinator.view?.openInApp = openInApp } }

    init(coordinator: ReplyTextCoordinator) {
        self.coordinator = coordinator
        super.init(frame: .zero)
        DispatchQueue.main.async { [weak self] in self?.installTextView() }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func installTextView() {
        // TextKit 1 built explicitly, as on iOS: a view made on TextKit 2 falls back to TextKit 1 when
        // its layout manager is read, which the copy buttons and the measurement do.
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: bounds.width, height: .greatestFiniteMagnitude))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let view = ReplyNativeTextView(frame: bounds, textContainer: container)
        view.isEditable = false; view.isSelectable = true
        view.drawsBackground = false
        view.linkTextAttributes = [:]
        view.selectedTextAttributes = [.backgroundColor: NSColor(Theme.textSelection)]
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isVerticallyResizable = false; view.isHorizontallyResizable = false
        view.textContainer?.widthTracksTextView = true
        view.autoresizingMask = [.width, .height]
        view.openInApp = openInApp
        view.delegate = coordinator
        coordinator.view = view
        addSubview(view)
        if let document { coordinator.update(document) }
        measurement = nil
    }

    func update(_ document: ReplyDocument) {
        self.document = document
        coordinator.update(document)
    }

    func replySize(for width: CGFloat) -> CGSize {
        // 首次排版不依赖 NSTextView；选中文字时仍按正在显示的旧文档测量。
        if let view = coordinator.view { return view.replySize(for: width) }
        guard let document else { return CGSize(width: width, height: 0) }
        return measurement!.size(document.text, width: width)
    }
}

@MainActor private final class ReplyTextMeasurement {
    private var sourceText: NSAttributedString?
    private var measuredSizes: [CGFloat: CGSize] = [:]
    private let layout = ReplyTextLayout()

    func size(_ text: NSAttributedString, width: CGFloat) -> CGSize {
        #if DEBUG
        let metrics = TimelineScrollMetrics.active
        let start = metrics?.start()
        defer { if let start { metrics?.record("measure", since: start) } }
        #endif
        // 测量用的 TextKit 也会整理字体属性，保存输入副本以免误判为新正文。
        // A new text replaces only the tail it changed, so the next layout covers only those lines.
        if let sourceText {
            let prefix = ReplyTextEdit.commonPrefix(sourceText, text)
            if prefix != sourceText.length || prefix != text.length {
                layout.replaceTail(from: prefix, with: text)
                self.sourceText = text.copy() as? NSAttributedString
                measuredSizes.removeAll(keepingCapacity: true)
            }
        } else {
            layout.setText(text)
            sourceText = text.copy() as? NSAttributedString
            measuredSizes.removeAll(keepingCapacity: true)
        }
        if let size = measuredSizes[width] { return size }
        #if DEBUG
        metrics?.count("textLayout")
        #endif
        let size = layout.size(width: width)
        // 保留少量候选宽度，兼顾 SwiftUI 的交替测量和连续调整窗口大小。
        if measuredSizes.count >= 4 { measuredSizes.removeAll(keepingCapacity: true) }
        measuredSizes[width] = size
        return size
    }
}

extension ReplyTextCoordinator: NSTextViewDelegate {
    func textViewDidChangeSelection(_ notification: Notification) { changed() }
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let url = link as? URL { openLink(url); return true }
        return false
    }
}

final class ReplyNativeTextView: NSTextView {
    // 测量不能修改正在显示的容器：SwiftUI 会探测并放弃不同的候选宽度。
    private let measurement = ReplyTextMeasurement()

    func replySize(for width: CGFloat) -> CGSize {
        // At the width the view shows, its own layout is the size: an append lays out the lines it
        // changed once, and drawing reuses that layout. Another width is a probe SwiftUI may discard,
        // so it goes to the separate measurement and the displayed wrapping stays as it is.
        guard let layout = layoutManager, let container = textContainer,
              container.containerSize.width == width else { return measurement.size(replyStorage, width: width) }
        do {
            #if DEBUG
            let metrics = TimelineScrollMetrics.active
            let start = metrics?.start()
            defer { if let start { metrics?.record("measure", since: start) } }
            if layout.firstUnlaidCharacterIndex() < replyStorage.length { metrics?.count("textLayout") }
            #endif
            layout.ensureLayout(for: container)
        }
        // Empty text or text ending in a line break has an extra line, which the view sizes from its
        // typing attributes and the measurement from the text; the measurement's height is the one
        // the row has always had.
        if layout.extraLineFragmentTextContainer != nil { return measurement.size(replyStorage, width: width) }
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }
    var openInApp: ((URL) -> Void)?
    private var menuURL: URL?
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let point = convert(event.locationInWindow, from: nil)
        let index = characterIndexForInsertion(at: point)
        guard index < replyStorage.length,
              let url = replyStorage.attribute(.link, at: index, effectiveRange: nil) as? URL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return menu }
        menuURL = url
        menu.addItem(.separator())
        let inside = NSMenuItem(title: String(localized: "应用内打开", bundle: AppBuild.resources), action: #selector(openMenuLinkInApp), keyEquivalent: "")
        inside.target = self
        if openInApp != nil { menu.addItem(inside) }
        let outside = NSMenuItem(title: String(localized: "默认浏览器打开", bundle: AppBuild.resources), action: #selector(openMenuLinkExternally), keyEquivalent: "")
        outside.target = self; menu.addItem(outside)
        let copy = NSMenuItem(title: String(localized: "复制链接", bundle: AppBuild.resources), action: #selector(copyMenuLink), keyEquivalent: "")
        copy.target = self; menu.addItem(copy)
        return menu
    }
    @objc private func openMenuLinkInApp() { if let menuURL { openInApp?(menuURL) } }
    @objc private func openMenuLinkExternally() { if let menuURL { NSWorkspace.shared.open(menuURL) } }
    @objc private func copyMenuLink() { if let menuURL { Pasteboard.copy(menuURL.absoluteString) } }
    var replyStorage: NSTextStorage { textStorage! }
    var replySelectedRange: NSRange {
        get { selectedRange() }
        set { setSelectedRange(newValue) }
    }
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { setSelectedRange(NSRange(location: 0, length: 0)) }
        return resigned
    }
    /// A button per code block; its action reads the block's current text, so a streamed code block
    /// keeps its button and only a change in the number of blocks makes new ones.
    var codes: [ReplyDocument.Code] = [] { didSet { if codes.count != oldValue.count { rebuildButtons() } } }
    private var copyButtons: [NSButton] = []
    func invalidateReplyLayout() { invalidateIntrinsicContentSize(); needsLayout = true; needsDisplay = true }
    private func rebuildButtons() {
        copyButtons.forEach { $0.removeFromSuperview() }
        copyButtons = codes.indices.map { index in
            let button = NSButton(image: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: String(localized: "复制代码", bundle: AppBuild.resources))!, target: self, action: #selector(copyCode(_:)))
            button.tag = index; button.isBordered = false; button.toolTip = String(localized: "复制代码", bundle: AppBuild.resources)
            addSubview(button)
            return button
        }
    }
    @objc private func copyCode(_ sender: NSButton) { Pasteboard.copy(codes[sender.tag].text) }
    override func layout() {
        super.layout()
        for (index, rect) in codeRects.enumerated() { copyButtons[index].frame = CGRect(x: max(0, bounds.width - 30), y: rect.minY, width: 26, height: 22) }
    }
    private var codeRects: [CGRect] {
        guard let layout = layoutManager, let container = textContainer else { return [] }
        return codes.map {
            let glyphs = layout.glyphRange(forCharacterRange: $0.range, actualCharacterRange: nil)
            let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            return CGRect(x: 0, y: rect.minY, width: bounds.width, height: rect.height)
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(Theme.surface2).setFill()
        for rect in codeRects { NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill() }
        super.draw(dirtyRect)
    }
}
#else
struct NativeReplyText: UIViewRepresentable {
    let document: ReplyDocument
    /// Kept for the macOS interface; the phone measures with its text view.
    var sizes: ReplyTextSizes? = nil
    let openLink: (URL) -> Void
    let openInApp: ((URL) -> Void)?
    let selectionChanged: (Bool) -> Void
    func makeCoordinator() -> ReplyTextCoordinator { ReplyTextCoordinator() }
    func makeUIView(context: Context) -> ReplyNativeTextView {
        let view = ReplyNativeTextView()
        view.isEditable = false; view.isSelectable = true; view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.linkTextAttributes = [:]
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.delegate = context.coordinator
        context.coordinator.view = view
        return view
    }
    func updateUIView(_ view: ReplyNativeTextView, context: Context) {
        context.coordinator.openLink = openLink
        view.openInApp = openInApp
        context.coordinator.selectionChanged = selectionChanged
        context.coordinator.update(document)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: ReplyNativeTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        return view.replySize(for: width)
    }
}

extension ReplyTextCoordinator: UITextViewDelegate {
    func textViewDidChangeSelection(_ textView: UITextView) {
        if !applying { (textView as? ReplyNativeTextView)?.revealMovingSelection() }
        changed()
    }
    func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
        guard case .link(let url) = textItem.content else { return defaultAction }
        return UIAction { [weak self] _ in self?.openLink(url) }
    }
    func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
        guard case .link(let url) = textItem.content,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let openInApp = (textView as? ReplyNativeTextView)?.openInApp else {
            return UITextItem.MenuConfiguration(menu: defaultMenu)
        }
        let action = UIAction(title: String(localized: "应用内打开", bundle: AppBuild.resources), image: UIImage(systemName: "globe")) { _ in openInApp(url) }
        return UITextItem.MenuConfiguration(menu: UIMenu(children: [action] + defaultMenu.children))
    }
}

final class ReplyNativeTextView: UITextView {
    var openInApp: ((URL) -> Void)?
    // UIKit 的 usingTextLayoutManager 工厂初始化器不能用于带存储属性的 Swift 子类。
    convenience init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: .zero)
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
    }
    var replyStorage: NSTextStorage { textStorage }
    var replySelectedRange: NSRange {
        get { selectedRange }
        set { selectedRange = newValue }
    }
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { selectedRange = NSRange(location: 0, length: 0) }
        return resigned
    }
    private var previousSelection = NSRange(location: 0, length: 0)
    /// 文字自身不滚动；拖动选区端点到可视区外时滚动外层会话。
    func revealMovingSelection() {
        let old = previousSelection
        previousSelection = selectedRange
        guard isFirstResponder, selectedRange.length > 0 else { return }
        let offset = old.length > 0 && old.location != selectedRange.location ? selectedRange.location : NSMaxRange(selectedRange)
        guard let position = position(from: beginningOfDocument, offset: offset) else { return }
        var parent = superview
        while let candidate = parent {
            if let scroll = candidate as? UIScrollView, scroll.isScrollEnabled {
                let rect = convert(caretRect(for: position), to: scroll).insetBy(dx: 0, dy: -18)
                scroll.scrollRectToVisible(rect, animated: false)
                return
            }
            parent = candidate.superview
        }
    }
    var codes: [ReplyDocument.Code] = [] { didSet { rebuildButtons() } }
    private var copyButtons: [UIButton] = []
    private var codeBackgrounds: [UIView] = []
    // SwiftUI 会重复试探尺寸；避免每次让 UITextView 临时改容器宽度并重新排版。
    private var measuredSizes: [CGFloat: CGSize] = [:]
    func replySize(for width: CGFloat) -> CGSize {
        if let size = measuredSizes[width] { return size }
        let size = CGSize(width: width, height: ceil(sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height))
        if measuredSizes.count >= 4 { measuredSizes.removeAll(keepingCapacity: true) }
        measuredSizes[width] = size
        return size
    }
    func invalidateReplyLayout() {
        measuredSizes.removeAll(keepingCapacity: true)
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }
    private func rebuildButtons() {
        copyButtons.forEach { $0.removeFromSuperview() }
        codeBackgrounds.forEach { $0.removeFromSuperview() }
        codeBackgrounds = codes.map { _ in
            let background = UIView()
            background.backgroundColor = UIColor(Theme.surface2)
            background.layer.cornerRadius = 8
            background.isUserInteractionEnabled = false
            insertSubview(background, at: 0)
            return background
        }
        copyButtons = codes.indices.map { index in
            let button = UIButton(type: .system)
            button.setImage(UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11)), for: .normal)
            button.tintColor = UIColor(Theme.muted)
            button.accessibilityLabel = String(localized: "复制代码", bundle: AppBuild.resources)
            let code = codes[index].text
            button.addAction(UIAction { _ in Pasteboard.copy(code) }, for: .touchUpInside)
            addSubview(button)
            return button
        }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        for (index, code) in codes.enumerated() {
            let glyphs = layoutManager.glyphRange(forCharacterRange: code.range, actualCharacterRange: nil)
            let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            codeBackgrounds[index].frame = CGRect(x: 0, y: rect.minY, width: bounds.width, height: rect.height)
            copyButtons[index].frame = CGRect(x: max(0, bounds.width - 32), y: rect.minY, width: 30, height: 24)
        }
    }
}
#endif
