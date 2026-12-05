// Block-level Markdown for assistant messages. Inline styling uses AttributedString's Markdown parser;
// blocks (headings, lists, quotes, fenced code, tables, rules) are split here.

import PaseoKit
import SwiftUI
import UniformTypeIdentifiers

struct MarkdownView: View {
    /// Extra leading between wrapped lines; the system default is tight for Chinese body text.
    static let lineSpacing: CGFloat = 5
    let text: String
    // 用户粘贴的表格只做本地排版，不因同条消息含图片或图表而加载外部资源。
    var renderMedia = true
    var continuousSelection = false
    @State private var localRenderCache = MarkdownRenderCache()
    @Environment(\.findQuery) private var findQuery
    @Environment(\.timelineRenderRow) private var renderRow

    /// A timeline row's reply parses into the session's render cache, which outlives this view.
    private var renderCache: MarkdownRenderCache { renderRow?.entry.markdown ?? localRenderCache }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if continuousSelection {
                ForEach(ReplyTextSection.split(renderCache.blocks(text))) { section in
                    if section.isText { ReplyTextView(blocks: section.blocks, section: section.id) }
                    else { view(for: section.blocks[0], section: section.id) }
                }
            } else {
                ForEach(Array(renderCache.blocks(text).enumerated()), id: \.offset) { index, block in
                    view(for: block, section: index)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func view(for block: MarkdownBlock, section: Int) -> some View {
        switch block {
        case .heading(let level, let s):
            inline(s).font(.ui(size: Theme.content + CGFloat(max(0, 4 - level)) * 1.5, weight: .bold))
                .padding(.top, 4)
        case .paragraph(let s):
            inline(s).font(.ui(size: Theme.content)).lineSpacing(Self.lineSpacing)
        case .list(let items):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(item.marker).foregroundStyle(Theme.muted).monospacedDigit()
                        // Wrap long items instead of truncating them with "…".
                        inline(item.text).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.ui(size: Theme.content))
                    .lineSpacing(Self.lineSpacing)
                    .padding(.leading, CGFloat(item.indent) * 14)
                }
            }
        case .quote(let s):
            inline(s).font(.ui(size: Theme.content)).lineSpacing(Self.lineSpacing).foregroundStyle(Theme.muted)
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(Theme.border).frame(width: 3) }
        case .code(let lang, let code):
            CodeBlock(code: code, language: lang)
        case .table(let rows, let aligns):
            table(rows: rows, aligns: aligns, section: section)
        case .rule:
            Divider()
        case .image(let alt, let url):
            if renderMedia { MarkdownImage(alt: alt, url: url) }
            else { Text("![\(alt)](\(url))").font(.ui(size: Theme.content)) }
        case .visualization(let reference):
            if renderMedia { VisualizationPreview(reference: reference) }
            else { Text(reference.marker).font(.ui(size: Theme.content)) }
        }
    }

    @ViewBuilder private func table(rows: [[String]], aligns: [TextAlignment], section: Int) -> some View {
        #if os(macOS) && DEBUG
        if let table = Self.tableOverride {
            table(rows, aligns, section, renderCache)
        } else {
            grid(rows: rows, aligns: aligns)
        }
        #else
        grid(rows: rows, aligns: aligns)
        #endif
    }

    private func grid(rows: [[String]], aligns: [TextAlignment]) -> some View {
        MarkdownTable(rows: rows, aligns: aligns, measures: tableMeasures, cell: { tableCell(TableCellText.markdown($0)) })
    }

    #if os(macOS) && DEBUG
    static var tableOverride: (([[String]], [TextAlignment], Int, MarkdownRenderCache) -> AnyView)?
    #endif

    /// Where a table's cell sizes come from. On the Mac they are measured from each cell's text and kept with the
    /// reply's parsed Markdown; on iOS, where no test compares them with what the cells draw, each cell is asked.
    private var tableMeasures: MarkdownRenderCache? {
        #if os(macOS)
        renderCache
        #else
        nil
        #endif
    }

    #if DEBUG
    /// Set by a test: every table cell is built the full way, as one with a web link is.
    static var fullTableCells = false
    #endif

    private func inline(_ s: String) -> some View {
        HoverableMarkdownText(attributed: attributed(s)).equatable()
    }

    /// A table cell's text. A cell with a web link gets the link's hover preview, keyboard access, context menu
    /// and VoiceOver actions; a cell without one is plain text, which has none of those to give, and costs a
    /// table of hundreds of cells far less to mount. File and command links open on a click in both.
    @ViewBuilder private func tableCell(_ s: String) -> some View {
        let text = attributed(s)
        #if DEBUG
        let full = Self.fullTableCells || !HoverableMarkdownText.webURLs(in: text).isEmpty
        #else
        let full = !HoverableMarkdownText.webURLs(in: text).isEmpty
        #endif
        if full { HoverableMarkdownText(attributed: text).equatable() }
        else { PlainMarkdownText(attributed: text).equatable() }
    }

    private func attributed(_ s: String) -> AttributedString {
        renderCache.inline(s, query: findQuery) {
            var attributed = InlineMarkdown.parse(s)
            FileLink.annotate(&attributed)
            // Keep links recognizable without relying on color alone.
            for run in attributed.runs where run.link != nil {
                attributed[run.range].underlineStyle = .single
            }
            highlight(&attributed, findQuery)
            return attributed
        }
    }
}

/// Text stays native and selectable; the renderer only records the actual web-link hit areas.
private struct WebLinkAttribute: TextAttribute { let url: URL }

private final class WebLinkHitAreas {
    var areas: [(CGRect, URL)] = []
}

private struct WebLinkRenderer: TextRenderer {
    let hitAreas: WebLinkHitAreas
    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        var areas: [(CGRect, URL)] = []
        for line in layout {
            for run in line {
                if let link = run[WebLinkAttribute.self] {
                    areas.append((run.typographicBounds.rect, link.url))
                }
                context.draw(run)
            }
        }
        hitAreas.areas = areas
    }
}

/// Equal while its text is equal, so a table that gains a row or a reply whose body runs again does not
/// re-run the text views whose text stayed the same.
private struct HoverableMarkdownText: View, Equatable {
    let attributed: AttributedString
    @Environment(\.linkActions) private var links
    @State private var hitAreas = WebLinkHitAreas()
    @State private var hoveredURL: URL?
    @State private var anchor = CGRect.zero
    @State private var presented = false
    @State private var pending: Task<Void, Never>?
    @State private var closing: Task<Void, Never>?
    @State private var pointerInPopover = false
    @State private var keyboardPresentation = false

    nonisolated static func == (a: Self, b: Self) -> Bool { a.attributed == b.attributed }

    private var text: Text { Self.text(attributed) }

    /// One `Text` per attribute run, web links marked for the renderer. A cell's text is built this way with or
    /// without a web link, so both draw the same pixels.
    static func text(_ attributed: AttributedString) -> Text {
        attributed.runs.reduce(Text("")) { result, run in
            let part = Text(AttributedString(attributed[run.range]))
            if let url = run.link, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                return result + part.customAttribute(WebLinkAttribute(url: url))
            }
            return result + part
        }
    }

    private var webURLs: [URL] { Self.webURLs(in: attributed) }

    /// The text's distinct web links, in order: what the hover preview, the menu and VoiceOver offer.
    static func webURLs(in attributed: AttributedString) -> [URL] {
        var seen = Set<URL>()
        return attributed.runs.compactMap { run in
            guard let url = run.link, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  seen.insert(url).inserted else { return nil }
            return url
        }
    }

    private func closeLater() {
        pending?.cancel()
        closing?.cancel()
        guard !keyboardPresentation else { return }
        StallRecorder.shared.count(.linkHoverTask)
        closing = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, !pointerInPopover else { return }
            presented = false
            hoveredURL = nil
        }
    }

    @ViewBuilder private func actions(for url: URL) -> some View {
        Button("应用内打开", systemImage: "globe") {
            presented = false
            links?.openInApp?(url)
        }.disabled(links?.openInApp == nil)
        Button("默认浏览器打开", systemImage: "arrow.up.right.square") {
            presented = false
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #endif
        }
        Button("复制链接", systemImage: "doc.on.doc") {
            Pasteboard.copy(url.absoluteString)
            presented = false
        }
    }

    var body: some View {
        #if DEBUG
        let _ = TimelineScrollMetrics.active?.count("markdownTextBody")
        #endif
        #if os(macOS)
        text.textRenderer(WebLinkRenderer(hitAreas: hitAreas))
            .focusable(!webURLs.isEmpty)
            .onKeyPress(.space) { showFromKeyboard() }
            .onKeyPress(.return) { showFromKeyboard() }
            .contextMenu {
                ForEach(webURLs, id: \.self) { url in
                    if webURLs.count == 1 { actions(for: url) }
                    else { Menu(url.absoluteString) { actions(for: url) } }
                }
            }
            .accessibilityActions {
                ForEach(webURLs, id: \.self) { url in
                    Button(String(localized: "应用内打开：\(url.absoluteString)", bundle: AppBuild.resources)) { links?.openInApp?(url) }
                    Button(String(localized: "默认浏览器打开：\(url.absoluteString)", bundle: AppBuild.resources)) { NSWorkspace.shared.open(url) }
                    Button(String(localized: "复制链接：\(url.absoluteString)", bundle: AppBuild.resources)) { Pasteboard.copy(url.absoluteString) }
                }
            }
            .onContinuousHover { phase in
                guard !keyboardPresentation else { return }
                switch phase {
                case .active(let point):
                    guard let hit = hitAreas.areas.first(where: { $0.0.contains(point) }) else {
                        closeLater()
                        return
                    }
                    closing?.cancel()
                    guard hit.1 != hoveredURL || !presented else { return }
                    pending?.cancel()
                    presented = false
                    hoveredURL = hit.1
                    anchor = hit.0
                    StallRecorder.shared.count(.linkHoverTask)
                    pending = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(450))
                        guard !Task.isCancelled else { return }
                        presented = true
                    }
                case .ended: closeLater()
                }
            }
            .overlay(alignment: .topLeading) {
                Color.clear.frame(width: max(1, anchor.width), height: max(1, anchor.height))
                    .allowsHitTesting(false)
                    .popover(isPresented: $presented, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(hoveredURL.map { [$0] } ?? webURLs, id: \.self) { url in
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(url.host() ?? url.absoluteString)
                                        .font(.ui(.caption)).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                        .help(url.absoluteString)
                                        .accessibilityLabel(url.absoluteString)
                                    actions(for: url)
                                }
                            }
                        }
                        .buttonStyle(.plain).padding(12).frame(maxWidth: 320, alignment: .leading)
                        .onHover { inside in
                            pointerInPopover = inside
                            if inside { closing?.cancel() } else { closeLater() }
                        }
                    }
                    .offset(x: anchor.minX, y: anchor.minY)
            }
            .onChange(of: presented) { _, visible in
                if !visible {
                    keyboardPresentation = false
                    pointerInPopover = false
                    closing?.cancel()
                }
            }
            .onDisappear { pending?.cancel(); closing?.cancel(); presented = false }
        #else
        Text(attributed)
        #endif
    }

    private func showFromKeyboard() -> KeyPress.Result {
        guard !webURLs.isEmpty else { return .ignored }
        pending?.cancel()
        closing?.cancel()
        hoveredURL = nil
        keyboardPresentation = true
        presented = true
        return .handled
    }
}

/// Draws text run by run, as `WebLinkRenderer` does, recording nothing.
private struct RunRenderer: TextRenderer {
    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line { context.draw(run) }
        }
    }
}

/// Text with no web link: native and selectable, its file and command links opened by a click through the
/// environment as any text's are. It is what `HoverableMarkdownText` is for such text, without the parts that
/// act only on a web link (focus, keys, hover, popover, VoiceOver actions) and their state. Equal while its text
/// is equal.
private struct PlainMarkdownText: View, Equatable {
    let attributed: AttributedString

    var body: some View {
        #if DEBUG
        let _ = TimelineScrollMetrics.active?.count("markdownTextBody")
        #endif
        #if os(macOS)
        HoverableMarkdownText.text(attributed).textRenderer(RunRenderer())
            // The same empty menu `HoverableMarkdownText` has without a web link, so a right click does what it did.
            .contextMenu { ForEach([URL](), id: \.self) { _ in EmptyView() } }
        #else
        Text(attributed)
        #endif
    }
}

/// Bordered table like the official app: short columns keep their natural width, long ones wrap.
struct MarkdownTable<Cell: View>: View {
    let rows: [[String]]
    let aligns: [TextAlignment]
    /// Measures each cell's text for the layout; nil asks each cell's view for its size.
    var measures: MarkdownRenderCache? = nil
    let cell: (String) -> Cell

    private var columns: Int { rows.map(\.count).max() ?? 0 }
    @State private var selectingCells = false
    @State private var selection: TableCellRange?
    @State private var placement = TablePlacement()
    @State private var coordinateSpace = UUID()
    @State private var copied = false
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Menu(copied ? "已复制" : "复制表格") {
                    if !rows.isEmpty, columns > 0 {
                        copyActions(TableCellRange(anchor: .init(row: 0, column: 0), end: .init(row: rows.count - 1, column: columns - 1)))
                    }
                }
                Button(selectingCells ? "完成区域选择" : "选择单元格区域") {
                    selectingCells.toggle()
                    selection = nil
                }
                if let selection {
                    Menu("复制所选区域") { copyActions(selection) }
                    Button("取消选择") { self.selection = nil }
                }
                Spacer(minLength: 0)
            }.font(.ui(.caption)).buttonStyle(.borderless)
            #if os(macOS)
            HeldTableGrid(content: grid)
            #else
            grid
            #endif
        }
        .onChange(of: rows) { selection = nil; copied = false }
    }

    @ViewBuilder private func copyActions(_ range: TableCellRange) -> some View {
        Button("复制为 Markdown") { Pasteboard.copy(range.markdown(from: rows)); copied = true }
        Button("复制为表格") { TableClipboard.copyTSV(range.text(from: rows)); copied = true }
    }

    private func cellAt(_ point: CGPoint) -> TableCellPosition? {
        placement.cell(at: point)
    }

    private var grid: some View {
        let fontSize = TableCellText.fontSize
        return TableLayout(columns: columns, measures: measures, placement: placement) {
            ForEach(Array(rows.enumerated()), id: \.offset) { r, row in
                ForEach(0..<columns, id: \.self) { c in
                    let align = c < aligns.count ? aligns[c] : .leading
                    let text = c < row.count ? row[c] : ""
                    cell(text)
                        .fontWeight(r == 0 ? .semibold : .regular)
                        .multilineTextAlignment(align)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: frameAlignment(align))
                        .background(selection?.contains(.init(row: r, column: c)) == true ? Theme.accent.opacity(0.22) : (r == 0 ? Theme.surface2 : .clear))
                        .contentShape(Rectangle())
                        .modifier(TableCellSelectionGesture(enabled: selectingCells) {
                            let position = TableCellPosition(row: r, column: c)
                            selection = TableCellRange(anchor: position, end: position)
                            copied = false
                        })
                        .accessibilityAction(named: "选择单元格") {
                            selectingCells = true
                            let position = TableCellPosition(row: r, column: c)
                            selection = TableCellRange(anchor: position, end: position)
                            copied = false
                        }
                        .overlay(alignment: .trailing) {
                            if c < columns - 1 { Rectangle().fill(Theme.border).frame(width: 1) }
                        }
                        .overlay(alignment: .bottom) {
                            if r < rows.count - 1 { Rectangle().fill(Theme.border).frame(height: 1) }
                        }
                        .layoutValue(key: TableCellSizeKey.self,
                                     value: TableCellSize(text: text, header: r == 0, fontSize: fontSize, displayScale: displayScale))
                }
            }
        }
        .font(.ui(size: fontSize))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border))
        .coordinateSpace(name: coordinateSpace)
        .modifier(TableRegionSelectionGesture(enabled: selectingCells, coordinateSpace: coordinateSpace) { start, end in
            if let start = cellAt(start), let end = cellAt(end) {
                selection = TableCellRange(anchor: start, end: end)
                copied = false
            }
        })
        .help(selectingCells ? "双击选择单元格，长按拖动选择区域" : "拖动选择文字；选择单元格区域可复制多格内容")
    }

    private func frameAlignment(_ a: TextAlignment) -> Alignment {
        switch a { case .center: .center; case .trailing: .trailing; default: .leading }
    }
}

#if os(macOS)
/// Only the grid holds its width. The toolbar and the rest of the reply still take the live proposal.
private struct HeldTableGrid<Content: View>: View {
    @State private var hold = TableWidthHold()
    let content: Content

    var body: some View {
        TableGridViewport(heldWidth: hold.width, observeWidth: hold.offer) {
            // Move the grid as a unit when wrapping prose changes its vertical position.
            content.geometryGroup()
        }
        .clipped()
        .onAppear { hold.appear() }
        .onDisappear { hold.disappear() }
    }
}

@MainActor @Observable private final class TableWidthHold {
    private static let settleDelay: Duration = .milliseconds(150)
    private(set) var width: CGFloat?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var acceptsOffers = true

    func appear() { acceptsOffers = true }

    func offer(_ offered: CGFloat) {
        guard acceptsOffers else { return }
        pending?.cancel()
        pending = nil
        guard offered != width else { return }
        if width == nil {
            width = offered
            return
        }

        pending = Task { [weak self] in
            do { try await Task.sleep(for: Self.settleDelay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.width = offered
            self?.pending = nil
        }
    }

    func disappear() {
        acceptsOffers = false
        pending?.cancel()
        pending = nil
        width = nil
    }
}

/// The viewport takes the live width for clipping, but the grid gets the same proposal throughout a drag.
private struct TableGridViewport: Layout {
    let heldWidth: CGFloat?
    let observeWidth: @MainActor @Sendable (CGFloat) -> Void

    struct Cache {
        var lastOffer: CGFloat?
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }
    // Changing the grid's content is independent of the width the parent offered.
    func updateCache(_ cache: inout Cache, subviews: Subviews) {}

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let offered = finiteWidth(proposal)
        let grid = subviews[0].sizeThatFits(ProposedViewSize(width: heldWidth ?? offered, height: nil))
        return CGSize(width: offered ?? grid.width, height: grid.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let offered = finiteWidth(proposal)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: heldWidth ?? offered, height: nil))
        // Use the placement proposal, since the stack also tries speculative widths when measuring.
        // Deliver it after layout, and never feed the held width back into the viewport's offered width.
        if let offered, heldWidth == nil || offered != cache.lastOffer {
            cache.lastOffer = offered
            DispatchQueue.main.async { [observeWidth] in observeWidth(offered) }
        }
    }

    // The viewport aligns by its own bounds, so a guide query need not lay out the grid.
    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout Cache) -> CGFloat? { nil }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout Cache) -> CGFloat? { nil }

    private func finiteWidth(_ proposal: ProposedViewSize) -> CGFloat? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return width
    }
}
#endif

/// 普通模式不安装单元格手势，让原生文本选择处理双击和拖动。
private struct TableCellSelectionGesture: ViewModifier {
    let enabled: Bool
    let select: () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.onTapGesture(count: 2, perform: select) }
        else { content }
    }
}

private struct TableRegionSelectionGesture: ViewModifier {
    let enabled: Bool
    let coordinateSpace: UUID
    let select: (CGPoint, CGPoint) -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            content.textSelection(.disabled)
                .highPriorityGesture(LongPressGesture(minimumDuration: 0.35).sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(coordinateSpace)))
                    .onChanged { value in
                        if case .second(true, let drag?) = value { select(drag.startLocation, drag.location) }
                    })
        } else { content.textSelection(.enabled) }
    }
}

/// Everything a table cell's size depends on besides the width it is offered. A stale size clips or pads
/// a cell, so each input to the cell's text layout is here: the cell's Markdown (which the cell parses the
/// same way every time; a find highlight changes only its background), the header's semibold weight, the
/// font size setting and the screen's scale.
struct TableCellSize: Hashable {
    var text: String
    var header: Bool
    var fontSize: CGFloat
    var displayScale: CGFloat

    /// What a size measured from the cell's text depends on; the screen's scale matters only to a size the
    /// cell's view gives.
    var measured: TableCellText.Key { .init(text: text, header: header, fontSize: fontSize) }
}

struct TableCellSizeKey: LayoutValueKey {
    static let defaultValue: TableCellSize? = nil
}

/// Row-major grid. Columns that fit get their one-line width; the remaining width is shared
/// equally among the wider ones (water-filling), never going below a readable minimum.
///
/// With `measures`, a cell's size is measured from its text and the cell's view is never asked; without, the
/// view is asked. Either way each cell's size is kept by its `TableCellSizeKey` across changes to the cells,
/// so a table that gains a row looks up only the new cells, plus the cells of any column whose width the new
/// row changes.
struct TableLayout: Layout {
    let columns: Int
    var minColumn = TableColumns.minColumn
    var measures: MarkdownRenderCache? = nil
    var placement: TablePlacement? = nil

    #if DEBUG
    /// Reports the grid's proposal and row count when it places cells in a mounted view.
    nonisolated(unsafe) static var didPlace: (@MainActor (CGFloat?, Int) -> Void)?
    /// Set by a test: each cell's view is asked as well as measured, the view's answer is used, and both go
    /// here (the key, the offered width or nil for one line, the view's size, the measured width or height).
    nonisolated(unsafe) static var check: (@MainActor (TableCellSize, CGFloat?, CGSize, CGFloat) -> Void)?
    #endif

    /// One cell's measured sizes. A window resize offers many widths, so only a few heights are kept.
    struct CellSizes {
        var idealWidth: CGFloat?
        var heights: [CGFloat: CGFloat] = [:]
    }

    struct Cache {
        var width: CGFloat?
        var sizes: ([CGFloat], [CGFloat])?
        var cells: [TableCellSize: CellSizes] = [:]
    }
    func makeCache(subviews: Subviews) -> Cache { Cache() }

    /// The table's column widths and row heights depend on every cell and are worked out again; each
    /// cell's own sizes stay while a cell with the same key remains. This reads every cell's key, which
    /// keeps the cache bounded by the table, and measures nothing.
    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        var kept: [TableCellSize: CellSizes] = [:]
        kept.reserveCapacity(subviews.count)
        for subview in subviews {
            if let key = subview[TableCellSizeKey.self], let sizes = cache.cells[key] { kept[key] = sizes }
        }
        cache = Cache(cells: kept)
    }

    private func measured(_ width: CGFloat?, _ subviews: Subviews, _ cache: inout Cache) -> ([CGFloat], [CGFloat]) {
        if cache.width == width, let sizes = cache.sizes { return sizes }
        let sizes = measure(width, subviews, &cache.cells)
        cache.width = width
        cache.sizes = sizes
        return sizes
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let (widths, heights) = measured(proposal.width, subviews, &cache)
        return CGSize(width: widths.reduce(0, +), height: heights.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let (widths, heights) = measured(bounds.width, subviews, &cache)
        #if DEBUG
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                TimelineScrollMetrics.active?.count("tableCellPlacement", min(subviews.count, widths.count * heights.count))
                Self.didPlace?(proposal.width, heights.count)
            }
        }
        #endif
        placement?.record(widths: widths, heights: heights)
        var y = bounds.minY
        for r in heights.indices {
            var x = bounds.minX
            for c in widths.indices {
                let i = r * columns + c
                guard i < subviews.count else { return }
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: widths[c], height: heights[r]))
                x += widths[c]
            }
            y += heights[r]
        }
    }

    #if os(macOS)
    // Cell alignment is local to the grid. Merging the cells' guides would place them again.
    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout Cache) -> CGFloat? { nil }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout Cache) -> CGFloat? { nil }
    #endif

    private func measure(_ available: CGFloat?, _ subviews: Subviews,
                         _ cells: inout [TableCellSize: CellSizes]) -> ([CGFloat], [CGFloat]) {
        guard columns > 0 else { return ([], []) }
        let rowCount = (subviews.count + columns - 1) / columns
        var ideal = [CGFloat](repeating: 0, count: columns)
        for (i, v) in subviews.enumerated() {
            ideal[i % columns] = max(ideal[i % columns], idealWidth(v, &cells))
        }
        let widths = TableColumns.widths(ideal: ideal, available: available, minColumn: minColumn)
        var heights = [CGFloat](repeating: 0, count: rowCount)
        for (i, v) in subviews.enumerated() {
            heights[i / columns] = max(heights[i / columns], height(v, at: widths[i % columns], &cells))
        }
        return (widths, heights)
    }

    /// The cell's one-line width, from the cache when a cell with the same key was measured.
    private func idealWidth(_ cell: LayoutSubview, _ cells: inout [TableCellSize: CellSizes]) -> CGFloat {
        guard let key = cell[TableCellSizeKey.self] else { return ceil(requestSize(cell, .unspecified).width) }
        if let width = cells[key]?.idealWidth { return width }
        let width = cellIdealWidth(cell, key)
        cells[key, default: CellSizes()].idealWidth = width
        return width
    }

    /// The cell's height when its column is `width` wide, from the cache when it was measured at that width.
    private func height(_ cell: LayoutSubview, at width: CGFloat, _ cells: inout [TableCellSize: CellSizes]) -> CGFloat {
        guard let key = cell[TableCellSizeKey.self] else { return ceil(requestSize(cell, ProposedViewSize(width: width, height: nil)).height) }
        if let height = cells[key]?.heights[width] { return height }
        let height = cellHeight(cell, key, at: width)
        var sizes = cells[key, default: CellSizes()]
        if sizes.heights.count >= 4 { sizes.heights.removeAll() }
        sizes.heights[width] = height
        cells[key] = sizes
        return height
    }

    /// A cell's one-line width: measured from its text, or asked of its view where there are no measures.
    private func cellIdealWidth(_ cell: LayoutSubview, _ key: TableCellSize) -> CGFloat {
        #if os(macOS)
        if let measures {
            let measured = MainActor.assumeIsolated { measures.tableCellIdealWidth(key.measured) }
            #if DEBUG
            if let check = Self.check {
                let asked = requestSize(cell, .unspecified)
                MainActor.assumeIsolated { check(key, nil, asked, measured) }
                return ceil(asked.width)
            }
            #endif
            return measured
        }
        #endif
        return ceil(requestSize(cell, .unspecified).width)
    }

    /// A cell's height at a column width: measured from its text, or asked of its view where there are no measures.
    private func cellHeight(_ cell: LayoutSubview, _ key: TableCellSize, at width: CGFloat) -> CGFloat {
        let proposal = ProposedViewSize(width: width, height: nil)
        #if os(macOS)
        if let measures {
            let measured = MainActor.assumeIsolated { measures.tableCellHeight(key.measured, width: width) }
            #if DEBUG
            if let check = Self.check {
                let asked = requestSize(cell, proposal)
                MainActor.assumeIsolated { check(key, width, asked, measured) }
                return ceil(asked.height)
            }
            #endif
            return measured
        }
        #endif
        return ceil(requestSize(cell, proposal).height)
    }

    /// Asks a cell's view for its size; the only place the table does.
    private func requestSize(_ cell: LayoutSubview, _ proposal: ProposedViewSize) -> CGSize {
        #if DEBUG
        let start = TimelineScrollMetrics.mainThreadStart()
        defer { TimelineScrollMetrics.mainThreadRecord("tableCellSize", since: start) }
        #endif
        return cell.sizeThatFits(proposal)
    }
}

/// How a table shares its width among its columns. Plain arithmetic, so a table's frames can be worked out
/// off the main actor as well as by its layout.
enum TableColumns {
    /// The narrowest a wrapping column gets.
    static let minColumn: CGFloat = 64

    /// The width of each column, from the widest one-line width of its cells and the width the table is
    /// offered (nil or infinite: each column at its one-line width).
    static func widths(ideal: [CGFloat], available: CGFloat?, minColumn: CGFloat) -> [CGFloat] {
        let total = ideal.reduce(0, +)
        guard let available, available.isFinite else { return ideal }
        if total <= available {
            // Stretch to the full width, extra space going to the wider columns.
            let extra = available - total
            return ideal.map { $0 + extra * $0 / max(total, 1) }
        }
        let floors = ideal.map { min($0, minColumn) }
        var lo: CGFloat = 0, hi = ideal.max() ?? 0
        for _ in 0..<30 {
            let cap = (lo + hi) / 2
            let sum = zip(ideal, floors).map { max($1, min($0, cap)) }.reduce(0, +)
            if sum > available { hi = cap } else { lo = cap }
        }
        return zip(ideal, floors).map { max($1, min($0, lo)) }
    }
}

/// Where a table's layout last placed its cells, in the table's own coordinates, for a drag that selects a
/// region of cells. The layout records it while placing; no view reads it while drawing, so recording it
/// starts no update.
final class TablePlacement {
    private(set) var widths: [CGFloat] = []
    private(set) var heights: [CGFloat] = []

    func record(widths: [CGFloat], heights: [CGFloat]) {
        self.widths = widths
        self.heights = heights
    }

    /// The cell under a point, or nil outside the table. A point on the line between two cells belongs to
    /// the later one, as `CGRect.contains` decides.
    func cell(at point: CGPoint) -> TableCellPosition? {
        guard let column = Self.index(at: point.x, in: widths), let row = Self.index(at: point.y, in: heights) else { return nil }
        return TableCellPosition(row: row, column: column)
    }

    private static func index(at offset: CGFloat, in lengths: [CGFloat]) -> Int? {
        var start: CGFloat = 0
        for (index, length) in lengths.enumerated() {
            if offset >= start, offset < start + length { return index }
            start += length
        }
        return nil
    }
}

/// A table cell's text measured without its view. The cell draws its Markdown as `Text` in the table font,
/// semibold in the header, with the inline styles of its runs; bold, italic and code choose a run's font, and
/// fonts are all a size depends on (links, colours and a find highlight change none). String drawing measures
/// the same characters in those fonts, so a table's frames are known before any cell's view exists, and can be
/// worked out off the main actor.
enum TableCellText {
    /// What a cell's measured size depends on besides the width it is offered.
    struct Key: Hashable {
        var text: String
        var header: Bool
        var fontSize: CGFloat
    }

    /// The table's font size: one step below reply text.
    static var fontSize: CGFloat { Theme.content - 1 }

    /// Around a cell's text: 12 points left and right, 8 above and below.
    static let padding = CGSize(width: 24, height: 16)

    /// A cell's Markdown as its text view parses it: `<br>` breaks the line.
    static func markdown(_ cell: String) -> String { cell.replacingOccurrences(of: "<br>", with: "\n") }

    #if os(macOS)
    /// A cell's sizes, padding included: its one-line width and its height at up to four cell widths. `text`
    /// is the cell's text in its fonts, kept to measure a height at another width.
    struct Sizes: @unchecked Sendable {
        let text: NSAttributedString
        var idealWidth: CGFloat
        var heights: [CGFloat: CGFloat] = [:]
    }

    /// The cell's characters with the font each run draws in.
    static func measurable(_ parsed: AttributedString, header: Bool, fontSize: CGFloat) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for run in parsed.runs {
            let intent = run.inlinePresentationIntent ?? []
            let weight: NSFont.Weight = intent.contains(.stronglyEmphasized) ? .bold : header ? .semibold : .regular
            var font = AppFont.platform(size: fontSize, weight: weight)
            if intent.contains(.emphasized),
               let italic = CTFontCreateCopyWithSymbolicTraits(font as CTFont, 0, nil, .traitItalic, .traitItalic) {
                font = italic as NSFont
            }
            result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: [.font: font]))
        }
        return result
    }

    /// The text's size when its lines may be `width` wide, or on one line when `width` is nil. String drawing's
    /// measure without font leading is the one that agrees with what the cell's `Text` draws: every line as tall as
    /// the table font's, also where Chinese or emoji fall back to a taller font. TextKit's layout manager makes
    /// those lines taller. It is safe on any thread.
    static func size(_ text: NSAttributedString, width: CGFloat?) -> CGSize {
        text.boundingRect(with: CGSize(width: width ?? 10_000_000, height: 10_000_000), options: [.usesLineFragmentOrigin],
                          context: nil).size
    }

    /// A cell's text and its one-line width.
    static func sizes(_ key: Key, parsed: AttributedString) -> Sizes {
        let text = measurable(parsed, header: key.header, fontSize: key.fontSize)
        return Sizes(text: text, idealWidth: ceil(size(text, width: nil).width) + padding.width)
    }

    /// A cell's height, padding included, when the cell is `cellWidth` wide.
    static func height(_ text: NSAttributedString, cellWidth: CGFloat) -> CGFloat {
        ceil(size(text, width: max(0, cellWidth - padding.width)).height) + padding.height
    }

    /// Every cell of a table measured as its layout will need it: each cell's one-line width, and, when the
    /// table's width is known, each cell's height at the width its column gets. Runs on any thread; `cells`
    /// already holding a cell's sizes skips it.
    static func prepare(_ rows: [[String]], width: CGFloat?, into cells: inout [Key: Sizes]) {
        let columns = rows.map(\.count).max() ?? 0
        guard columns > 0 else { return }
        let size = fontSize
        let keys = rows.enumerated().map { r, row in
            (0..<columns).map { c in Key(text: c < row.count ? row[c] : "", header: r == 0, fontSize: size) }
        }
        var ideal = [CGFloat](repeating: 0, count: columns)
        for row in keys {
            for (c, key) in row.enumerated() {
                if cells[key] == nil { cells[key] = sizes(key, parsed: InlineMarkdown.parse(markdown(key.text))) }
                ideal[c] = max(ideal[c], cells[key]!.idealWidth)
            }
        }
        guard let width else { return }
        let widths = TableColumns.widths(ideal: ideal, available: width, minColumn: TableColumns.minColumn)
        for row in keys {
            for (c, key) in row.enumerated() where cells[key]!.heights[widths[c]] == nil {
                cells[key]!.heights[widths[c]] = height(cells[key]!.text, cellWidth: widths[c])
            }
        }
    }
    #endif
}

struct CodeBlock: View {
    let code: String
    var language: String? = nil
    @State private var hovering = false
    @State private var copied = false
    @State private var renderCache = CodeRenderCache()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let language, !language.isEmpty {
                Text(language).font(.ui(size: 11)).foregroundStyle(Theme.muted)
                    .padding(.horizontal, 10).padding(.top, 7)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Group {
                    if SyntaxHighlight.language(for: language) != nil {
                        Text(renderCache.code(code, language: language ?? ""))
                    }
                    else { Text(code) }
                }
                .font(.ui(size: Theme.code))
                .textSelection(.enabled)
                .padding(10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .topTrailing) {
            Button {
                Pasteboard.copy(code)
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.ui(size: 11, weight: .medium))
                    .frame(width: 26, height: 24)
                    .background(Theme.surface1, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .foregroundStyle(copied ? Theme.dotSuccess : Theme.muted)
            .help("复制代码")
            .accessibilityLabel(copied ? "已复制" : "复制代码")
            .padding(5)
            // No hover on a touch screen: keep the copy button visible there.
            #if os(macOS)
            .opacity(hovering || copied ? 1 : 0)
            #endif
        }
        .onHover { hovering = $0 }
    }
}

/// 每条消息只保留当前版本；已闭合的段落不随尾部 token 重新解析。
@MainActor final class MarkdownRenderCache {
    private var text: String?
    private var stablePrefix = ""
    private var stableBlocks: [MarkdownBlock] = []
    private var value: [MarkdownBlock] = []
    private var inlines: [String: (query: String, value: AttributedString)] = [:]
    private struct OpenCode {
        var fence: String
        var language: String?
        var code: String
        var partialLine: String
        var prefix: [MarkdownBlock]
    }
    private var openCode: OpenCode?
    #if os(macOS)
    /// Each table cell's sizes, measured from its text, for every table of this Markdown; a cell no block holds
    /// any more is dropped when the blocks change.
    private var tableCells: [TableCellText.Key: TableCellText.Sizes] = [:]
    private var tableShaped: [TableCellText.Key: TableCellText.Shaped] = [:]
    private var tableGeometries: [Int: [TableGeometry]] = [:]

    // An ideal-width proposal arrives without a width; AppKit places it at the width it gets back.
    private var tableInputs: [Int: (rows: [[String]], widths: [CGFloat?])] = [:]
    #endif

    func blocks(_ next: String) -> [MarkdownBlock] {
        if text == next { return value }
        #if DEBUG
        let metrics = TimelineScrollMetrics.active
        let start = metrics?.start()
        defer { if let start { metrics?.record("markdown", since: start) } }
        #endif
        if let previous = text, var open = openCode, next.utf8.starts(with: previous.utf8) {
            let added = String(decoding: next.utf8.dropFirst(previous.utf8.count), as: UTF8.self)
            let newLines = (open.partialLine + added).components(separatedBy: "\n")
            // 结束围栏即使尚未换行也要交回完整解析；其余代码内容不再逐行扫描。
            if !newLines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(open.fence) }) {
                open.code += added
                open.partialLine = newLines.last ?? ""
                value = open.prefix + [.code(open.language, open.code)]
                openCode = open; text = next
                return value
            }
        }
        openCode = nil
        if !next.hasPrefix(stablePrefix) { stablePrefix = ""; stableBlocks = [] }
        let tail = String(next.dropFirst(stablePrefix.count))
        // 只有完整空行且不在代码围栏内才是稳定边界；表格、列表、未闭合围栏都留在尾部。
        var fence: String?
        var boundary = tail.startIndex
        var cursor = tail.startIndex
        while let newline = tail[cursor...].firstIndex(of: "\n") {
            let line = tail[cursor..<newline].trimmingCharacters(in: .whitespaces)
            let end = tail.index(after: newline)
            if let active = fence {
                if line.hasPrefix(active) { fence = nil }
            } else if line.hasPrefix("```") || line.hasPrefix("~~~") {
                fence = String(line.prefix(3))
            } else if line.isEmpty { boundary = end }
            cursor = end
        }
        if boundary > tail.startIndex {
            let committed = String(tail[..<boundary])
            stableBlocks += MarkdownBlock.parse(committed)
            stablePrefix += committed
        }
        value = stableBlocks + MarkdownBlock.parse(String(tail[boundary...]))
        text = next
        // CRLF 与 Character 换行扫描的边界不同，含 CR 的尾部沿用完整解析。
        if let fence, !tail.utf8.contains(13), !tail[cursor...].trimmingCharacters(in: .whitespaces).hasPrefix(fence),
           case .code(let language, let code) = value.last {
            openCode = OpenCode(fence: fence, language: language, code: code,
                                partialLine: code.components(separatedBy: "\n").last ?? "",
                                prefix: Array(value.dropLast()))
        }
        let strings = Set(value.flatMap(\.inlineStrings))
        inlines = inlines.filter { strings.contains($0.key) }
        #if os(macOS)
        tableCells = tableCells.filter { strings.contains($0.key.text) }
        discardRemovedTables()
        #endif
        return value
    }

    /// Whether the blocks for `text` are parsed.
    func holds(_ text: String) -> Bool { self.text == text }

    /// Takes blocks parsed off the main actor for `next`, unless this cache already holds them.
    func install(_ next: String, blocks: [MarkdownBlock]) {
        guard text != next else { return }
        text = next
        value = blocks
        stablePrefix = ""
        stableBlocks = []
        openCode = nil
        inlines.removeAll()
        #if os(macOS)
        let strings = Set(blocks.flatMap(\.inlineStrings))
        tableCells = tableCells.filter { strings.contains($0.key.text) }
        discardRemovedTables()
        #endif
    }

    #if os(macOS)
    /// Installs the geometry built at the reply width, or at its ideal width before the first width is known.
    func install(tables: (shaped: [TableCellText.Key: TableCellText.Shaped], geometries: [Int: TableGeometry]),
                 width: CGFloat?) {
        tableShaped.merge(tables.shaped) { _, prepared in prepared }
        for (section, geometry) in tables.geometries {
            guard value.indices.contains(section), case .table(let rows, _) = value[section] else { continue }
            tableInputs[section] = (rows, [width?.rounded()])
            tableGeometries[section] = [geometry]
        }
        pruneTableShapes()
    }

    func tableGeometry(section: Int, rows: [[String]], width: CGFloat?) -> TableGeometry {
        let fontSize = TableCellText.fontSize
        let width = width?.rounded()
        var held = tableGeometries[section] ?? []
        var widths = tableInputs[section]?.widths ?? []
        let previous = held.last
        let cellsChanged = tableInputs[section]?.rows != rows || previous?.fontSize != fontSize
        if cellsChanged {
            held.removeAll()
            widths.removeAll()
        }
        if let index = held.indices.first(where: { widths[$0] == width || held[$0].width == width }) {
            let geometry = held[index]
            // The next insertion evicts the width that was least recently used.
            if index != held.count - 1 {
                held.remove(at: index)
                let offered = widths.remove(at: index)
                held.append(geometry)
                widths.append(offered)
                tableGeometries[section] = held
                tableInputs[section] = (rows, widths)
            }
            return geometry
        }

        let geometry = TableGeometry.build(rows: rows, width: width, fontSize: fontSize,
                                           shaped: &tableShaped, reusing: previous)
        if held.count == 2 {
            held.removeFirst()
            widths.removeFirst()
        }
        held.append(geometry)
        widths.append(width)
        tableGeometries[section] = held
        tableInputs[section] = (rows, widths)
        if cellsChanged { pruneTableShapes() }
        return geometry
    }

    private func discardRemovedTables() {
        var removed = false
        for section in Array(tableGeometries.keys) {
            if value.indices.contains(section), case .table = value[section] { continue }
            tableGeometries[section] = nil
            tableInputs[section] = nil
            removed = true
        }
        if removed { pruneTableShapes() }
    }

    /// Keep current cells and allow up to two stale cells per held cell while text streams.
    private func pruneTableShapes() {
        guard !tableShaped.isEmpty else { return }
        var live: Set<ObjectIdentifier> = []
        for widths in tableGeometries.values {
            // The geometries in a section all hold the same shaped cells.
            guard let geometry = widths.last else { continue }
            for cell in geometry.cells { live.insert(ObjectIdentifier(cell)) }
        }
        if tableShaped.count > 3 * live.count {
            tableShaped = tableShaped.filter { live.contains(ObjectIdentifier($0.value)) }
        }
    }

    /// Takes table cells measured off the main actor. A cell measured here meanwhile keeps its sizes.
    func install(tableCells prepared: [TableCellText.Key: TableCellText.Sizes]) {
        tableCells.merge(prepared) { held, _ in held }
    }

    /// A table cell's one-line width, padding included.
    func tableCellIdealWidth(_ key: TableCellText.Key) -> CGFloat {
        tableCellSizes(key).idealWidth
    }

    /// A table cell's height, padding included, when the cell is `width` wide.
    func tableCellHeight(_ key: TableCellText.Key, width: CGFloat) -> CGFloat {
        var sizes = tableCellSizes(key)
        if let height = sizes.heights[width] { return height }
        #if DEBUG
        let metrics = TimelineScrollMetrics.active
        let start = metrics?.start()
        defer { if let start { metrics?.record("tableCellMeasure", since: start) } }
        #endif
        let height = TableCellText.height(sizes.text, cellWidth: width)
        if sizes.heights.count >= 4 { sizes.heights.removeAll() }
        sizes.heights[width] = height
        tableCells[key] = sizes
        return height
    }

    /// A cell's text in its fonts and its one-line width, measured the first time the cell is asked for.
    /// Its parsed Markdown is the one the cell's view drew, when the view parsed it first.
    private func tableCellSizes(_ key: TableCellText.Key) -> TableCellText.Sizes {
        if let sizes = tableCells[key] { return sizes }
        #if DEBUG
        let metrics = TimelineScrollMetrics.active
        let start = metrics?.start()
        defer { if let start { metrics?.record("tableCellMeasure", since: start) } }
        #endif
        let markdown = TableCellText.markdown(key.text)
        let parsed = inlines[markdown]?.value ?? InlineMarkdown.parse(markdown)
        let sizes = TableCellText.sizes(key, parsed: parsed)
        tableCells[key] = sizes
        return sizes
    }
    #endif

    func inline(_ text: String, query: String, _ make: () -> AttributedString) -> AttributedString {
        if let hit = inlines[text], hit.query == query { return hit.value }

        #if DEBUG
        let metrics = TimelineScrollMetrics.active
        let start = metrics?.start()
        defer { if let start { metrics?.record("inline", since: start) } }
        #endif
        let value = make()
        inlines[text] = (query, value)
        return value
    }
}

@MainActor final class CodeRenderCache {
    private var cache = CodeHighlightCache()
    func code(_ code: String, language: String) -> AttributedString {
        cache.highlight(code, language: language)
    }
}

enum MarkdownBlock: Equatable {
    /// 转义的竖线属于单元格内容，不能把它拆成新列。
    static func tableCells(_ line: String) -> [String] {
        var cells: [String] = [], cell = "", escaped = false
        var source = line.trimmingCharacters(in: .whitespaces)
        if source.hasPrefix("|") { source.removeFirst() }
        if source.hasSuffix("|") {
            let slashes = source.dropLast().reversed().prefix { $0 == "\\" }.count
            if slashes % 2 == 0 { source.removeLast() }
        }
        for c in source {
            if c == "|", !escaped { cells.append(cell.trimmingCharacters(in: .whitespaces)); cell = "" }
            else { cell.append(c) }
            if c == "\\" { escaped.toggle() } else { escaped = false }
        }
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        return cells
    }
    var inlineStrings: [String] {
        switch self {
        case .heading(_, let text), .paragraph(let text), .quote(let text): [text]
        case .list(let items): items.map(\.text)
        case .table(let rows, _): rows.flatMap { $0 }
        default: []
        }
    }

    struct ListItem: Equatable { let marker: String; let text: String; let indent: Int }
    case heading(Int, String)
    case paragraph(String)
    case list([ListItem])
    case quote(String)
    case code(String?, String)
    case table([[String]], [TextAlignment])
    case rule
    case image(alt: String, url: String)
    case visualization(VisualizationReference)

    static func parse(_ text: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var list: [ListItem] = []
        var quote: [String] = []
        var table: [[String]] = []
        var aligns: [TextAlignment] = []
        let lines = text.components(separatedBy: "\n")
        var i = 0

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
            if !list.isEmpty { blocks.append(.list(list)); list = [] }
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: "\n"))); quote = [] }
            if !table.isEmpty { blocks.append(.table(table, aligns)); table = []; aligns = [] }
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let fence = String(trimmed.prefix(3))
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(lines[i]); i += 1
                }
                blocks.append(.code(lang.isEmpty ? nil : lang, code.joined(separator: "\n")))
                i += 1
                continue
            }
            if trimmed.isEmpty { flush(); i += 1; continue }
            if let reference = VisualizationReference(marker: trimmed) {
                flush()
                blocks.append(.visualization(reference))
                i += 1; continue
            }
            // A line that is only an image: ![alt](url)
            if let m = trimmed.firstMatch(of: /^!\[([^\]]*)\]\(([^)\s]+)[^)]*\)$/) {
                flush()
                blocks.append(.image(alt: String(m.1), url: String(m.2)))
                i += 1; continue
            }
            if trimmed.range(of: #"^(#{1,6})\s+"#, options: .regularExpression) != nil {
                flush()
                let level = trimmed.prefix { $0 == "#" }.count
                blocks.append(.heading(level, String(trimmed.dropFirst(level)).trimmingCharacters(in: .whitespaces)))
                i += 1; continue
            }
            if trimmed.range(of: #"^([-*_])(\s*\1){2,}$"#, options: .regularExpression) != nil {
                flush(); blocks.append(.rule); i += 1; continue
            }
            let nextCells = i + 1 < lines.count ? tableCells(lines[i + 1]) : []
            let startsTable = trimmed.contains("|") && !nextCells.isEmpty && nextCells.allSatisfy {
                $0.range(of: #"^:?-{3,}:?$"#, options: .regularExpression) != nil
            }
            if (trimmed.hasPrefix("|") && trimmed.hasSuffix("|")) || startsTable || (!table.isEmpty && trimmed.contains("|")) {
                if !paragraph.isEmpty || !list.isEmpty || !quote.isEmpty { flush() }
                let cells = tableCells(trimmed)
                if cells.allSatisfy({ $0.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil }) {
                    aligns = cells.map { c in
                        c.hasPrefix(":") && c.hasSuffix(":") ? .center : c.hasSuffix(":") ? .trailing : .leading
                    }
                } else {
                    table.append(cells)
                }
                i += 1; continue
            }
            if trimmed.hasPrefix(">") {
                if !paragraph.isEmpty || !list.isEmpty || !table.isEmpty { flush() }
                quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                i += 1; continue
            }
            if let m = trimmed.range(of: #"^([-*+]|\d+[.)])\s+"#, options: .regularExpression) {
                if !paragraph.isEmpty || !quote.isEmpty || !table.isEmpty { flush() }
                let marker = trimmed[m].trimmingCharacters(in: .whitespaces)
                let indent = (line.prefix { $0 == " " }.count) / 2
                let shown = marker.first.map { "-*+".contains($0) } == true ? "•" : marker
                list.append(ListItem(marker: shown, text: String(trimmed[m.upperBound...]), indent: indent))
                i += 1; continue
            }
            if !list.isEmpty, line.hasPrefix("  ") {
                let last = list.removeLast()
                list.append(ListItem(marker: last.marker, text: last.text + " " + trimmed, indent: last.indent))
                i += 1; continue
            }
            if !list.isEmpty || !quote.isEmpty || !table.isEmpty { flush() }
            paragraph.append(line)
            i += 1
        }
        flush()
        return blocks
    }
}

/// First-seen copies of images the agent looked at, in Caches; entries unused for 30 days are dropped.
enum ImageSnapshotCache {
    private static let dir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent(AppBuild.applicationIdentifier ?? "Paseo", isDirectory: true)
            .appendingPathComponent("ImageSnapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        prune(d)
        return d
    }()

    private static func file(_ key: String) -> URL {
        dir.appendingPathComponent(key.replacingOccurrences(of: "/", with: "_"))
    }

    static func load(_ key: String) -> Data? {
        let url = file(key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    static func save(_ data: Data, key: String) { try? data.write(to: file(key)) }

    private static func prune(_ dir: URL) {
        let cutoff = Date().addingTimeInterval(-30 * 86400)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in files where ((try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) < cutoff {
            try? FileManager.default.removeItem(at: f)
        }
    }
}

/// Images in replies: web images load directly; file:// paths only exist on the agent's machine,
/// so they show when this app runs on that same machine and as a placeholder otherwise.
struct MarkdownImage: View {
    let alt: String
    let url: String
    var maxSize = CGSize(width: 520, height: 420)
    var alignment: Alignment = .leading
    /// Keep the first copy fetched under this key, so a file overwritten later still shows what was there.
    var cacheKey: String?
    /// 同一条消息里的图片地址（含自己）：大图里可以左右切换。
    var gallery: [String] = []
    @State private var lightbox: LightboxItem?
    @Namespace private var lightboxNS
    @State private var thumbnail: Image?
    @State private var thumbnailSize: CGSize?
    @State private var galleryKey = UUID().uuidString
    @Environment(\.lightboxGallery) private var sessionGallery
    @State private var tried = false
    @State private var exportType: UTType?
    @Environment(\.hostFileReader) private var reader
    @Environment(\.displayScale) private var displayScale

    private var sourceKey: String { Self.sourceKey(url, snapshotKey: cacheKey, reader: reader) }

    private static func sourceKey(_ url: String, snapshotKey: String?, reader: HostFileReader?) -> String {
        (reader?.cacheScope ?? "local") + "|" + (snapshotKey ?? url)
    }

    static func galleryPage(alt: String, url: String, snapshotKey: String? = nil, reader: HostFileReader?) -> LightboxPage? {
        if let scheme = URL(string: url)?.scheme, scheme == "http" || scheme == "https" { return nil }
        let key = sourceKey(url, snapshotKey: snapshotKey, reader: reader)
        return LightboxPage(id: key, title: alt, source: source(key: key, url: url, snapshotKey: snapshotKey, reader: reader))
    }
    private var pixels: Int { Int(max(maxSize.width, maxSize.height) * displayScale) }

    var body: some View {
        Group {
            if let thumbnail {
                thumbnail.resizable().scaledToFit()
                    .frame(maxWidth: maxSize.width, maxHeight: maxSize.height, alignment: alignment)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .imageExport(source, type: exportType)
                    .lightboxSource(sourceKey, in: lightboxNS)
                    .lightboxGalleryEntry(galleryKey, page: page(thumbnail))
                    .onTapGesture { openLightbox(thumbnail) }
            } else { placeholder(loading: !tried) }
        }
        .task(id: "\(sourceKey)|\(pixels)") {
            thumbnail = nil
            thumbnailSize = nil
            tried = false
            let cg = await loadImage(maxPixel: pixels)
            guard !Task.isCancelled else { return }
            thumbnail = cg.map { Image(decorative: $0, scale: displayScale) }
            thumbnailSize = cg.map { CGSize(width: $0.width, height: $0.height) }
            tried = true
            // 拖出时要先声明文件类型；字节刚读过，一般直接命中缓存。
            if cg != nil, let data = await source.load(), !Task.isCancelled { exportType = ImageExport.type(of: data) }
        }
        .help(alt.isEmpty ? String(localized: "点击放大", bundle: AppBuild.resources) : String(localized: "\(alt)（点击放大）", bundle: AppBuild.resources))
        .imageLightbox($lightbox, namespace: lightboxNS)
    }

    /// 大图自己按需取原图，这里先给缩略图垫底；缩略图尺寸只代表比例。
    private func page(_ thumbnail: Image) -> LightboxPage {
        LightboxPage(id: sourceKey, placeholder: thumbnail, title: alt, source: source, sourceType: exportType, size: thumbnailSize)
    }

    private func openLightbox(_ thumbnail: Image) {
        // 在会话里：整个会话的图片一起左右切换。
        if let item = sessionGallery?.item(startingAt: galleryKey), item.pages.count > 1 {
            lightbox = item
            return
        }
        let me = page(thumbnail)
        guard gallery.count > 1, let index = gallery.firstIndex(of: url) else {
            lightbox = LightboxItem(page: me)
            return
        }
        let scope = reader?.cacheScope ?? "local"
        let pages = gallery.enumerated().map { i, other in
            i == index ? me : LightboxPage(id: scope + "|" + other, title: alt,
                                           source: Self.source(key: scope + "|" + other, url: other, snapshotKey: nil, reader: reader))
        }
        lightbox = LightboxItem(pages: pages, index: index)
    }

    private var source: ImageSource { Self.source(key: sourceKey, url: url, snapshotKey: cacheKey, reader: reader) }

    private static func source(key: String, url: String, snapshotKey: String?, reader: HostFileReader?) -> ImageSource {
        ImageSource(name: url) {
            await TimelineImageLoader.shared.data(key: key, url: url, snapshotKey: snapshotKey, reader: reader)
        }
    }

    private func loadImage(maxPixel: Int?) async -> CGImage? {
        await TimelineImageLoader.shared.image(key: sourceKey, url: url, snapshotKey: cacheKey,
                                               maxPixel: maxPixel, reader: reader)
    }

    private func placeholder(loading: Bool) -> some View {
        HStack(spacing: 8) {
            if loading { ProgressView().controlSize(.small) } else { Image(systemName: "photo") }
            Text(alt.isEmpty || alt == "Image" ? String(localized: "图片（无法预览）", bundle: AppBuild.resources) : alt).lineLimit(1)
        }
        .font(.ui(size: 12))
        .foregroundStyle(Theme.muted)
        .padding(.horizontal, 12).frame(height: 32)
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 8))
        .help(url)
    }
}

/// Slash commands an agent suggests in inline code (`/compact`) become `paseo-cmd:` links; the agent view
/// appends a command the session knows to the composer draft (official 0.15 #8371). Unknown ones do nothing new.
enum CommandLink {
    static let scheme = "paseo-cmd"

    static func make(_ text: String) -> URL? {
        guard isCommand(text) else { return nil }
        return URL(string: scheme + ":" + text.dropFirst())
    }

    /// `/name` with no further slash or spaces (so it is not a path).
    static func isCommand(_ text: String) -> Bool {
        text.range(of: #"^/[A-Za-z][A-Za-z0-9_:.-]*$"#, options: .regularExpression) != nil
    }

    /// The command a link names: a `paseo-cmd:` link, or a Markdown link to `/name`.
    static func name(_ url: URL) -> String? {
        if url.scheme == scheme { return String(url.absoluteString.dropFirst(scheme.count + 1)).removingPercentEncoding }
        if let (path, line) = FileLink.parse(url), line == nil, isCommand(path) { return String(path.dropFirst()) }
        return nil
    }
}

/// File references in replies become `paseo-file:` links the agent view opens in a file tab.
/// Covers inline code that looks like a path (`Sources/App.swift:42`) and Markdown links to
/// relative or absolute paths (`[App.swift](Sources/App.swift#L42)`), and absolute paths written as plain text
/// (`/home/me/repo/notes.md`). Official: file links in agent-stream markdown.
enum FileLink {
    static let scheme = "paseo-file"

    /// `commands`: whether inline code like `/compact` becomes a command link. The inbox has no session to run
    /// one in, so it passes false.
    static func annotate(_ s: inout AttributedString, commands: Bool = true) {
        // Plain-text paths are linked after the walk: linking part of a run splits it.
        var plainPaths: [(range: Range<AttributedString.Index>, url: URL)] = []
        for run in s.runs {
            let range = run.range
            if let link = run.link {
                if let target = fileTarget(link) { s[range].link = target }
            } else if run.inlinePresentationIntent?.contains(.code) == true {
                let text = String(s[range].characters)
                if looksLikePath(text), let url = make(text) { s[range].link = url }
                else if commands, let url = CommandLink.make(text) { s[range].link = url }
            } else {
                plainPaths += absolutePaths(in: s[range])
            }
        }
        for path in plainPaths { s[path.range].link = path.url }
    }

    /// Absolute paths (`/…` or `~/…`, with an optional `:line`) in plain text, such as a findings file a seat names
    /// on its own line. Relative paths in prose stay text: too many ordinary words contain a slash.
    private static func absolutePaths(in run: AttributedSubstring) -> [(range: Range<AttributedString.Index>, url: URL)] {
        let text = String(run.characters)
        guard text.contains("/") else { return [] }
        var found: [(range: Range<AttributedString.Index>, url: URL)] = []
        for match in text.matches(of: #/~?/[A-Za-z0-9_@+./-]+(?::\d+(?::\d+)?)?/#) {
            // A path starts a word: not the tail of a URL or of a relative path.
            if match.range.lowerBound > text.startIndex {
                let before = text[text.index(before: match.range.lowerBound)]
                guard before.isWhitespace || "([<\"'`".contains(before) else { continue }
            }
            // A full stop after a path ends the sentence, not the file name.
            var token = String(text[match.range])
            while token.hasSuffix(".") { token.removeLast() }
            guard looksLikePath(token), let url = make(token) else { continue }
            let offset = text.distance(from: text.startIndex, to: match.range.lowerBound)
            let start = run.characters.index(run.startIndex, offsetBy: offset)
            let end = run.characters.index(start, offsetBy: token.count)
            found.append((start..<end, url))
        }
        return found
    }

    /// `path`, `path:12`, `path:12:3`, `path#L12`.
    static func parse(_ url: URL) -> (path: String, line: Int?)? {
        guard url.scheme == scheme else { return nil }
        let raw = url.absoluteString.dropFirst(scheme.count + 1)
        guard let decoded = String(raw).removingPercentEncoding else { return nil }
        return split(decoded)
    }

    private static func split(_ s: String) -> (String, Int?) {
        if let m = s.firstMatch(of: /^(.+?)#L(\d+)(?:-L?\d+)?$/) { return (String(m.1), Int(m.2)) }
        if let m = s.firstMatch(of: /^(.+?):(\d+)(?::\d+)?$/) { return (String(m.1), Int(m.2)) }
        return (s, nil)
    }

    private static func make(_ path: String) -> URL? {
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: ":#"))) ?? path
        return URL(string: scheme + ":" + encoded)
    }

    private static func fileTarget(_ url: URL) -> URL? {
        if url.isFileURL { return make(url.path + (url.fragment.map { "#" + $0 } ?? "")) }
        guard url.scheme == nil else { return nil }
        let s = url.absoluteString.removingPercentEncoding ?? url.absoluteString
        return looksLikePath(s) ? make(s) : nil
    }

    /// A path-ish token: no spaces, has a file extension or a slash, not a URL or a bare number/flag.
    static func looksLikePath(_ raw: String) -> Bool {
        let s = split(raw).0
        guard !s.isEmpty, s.count < 300, !s.contains(" "), !s.contains("://"), !s.hasPrefix("-") else { return false }
        guard s.range(of: #"^[~./A-Za-z0-9_@+-][A-Za-z0-9_@+./-]*$"#, options: .regularExpression) != nil else { return false }
        let last = (s as NSString).lastPathComponent
        let ext = (last as NSString).pathExtension
        let hasExt = !ext.isEmpty && ext.count <= 10 && ext.range(of: #"^[A-Za-z][A-Za-z0-9]*$"#, options: .regularExpression) != nil
            && !(last as NSString).deletingPathExtension.isEmpty
        return hasExt && (s.contains("/") || raw != s || knownExtensions.contains(ext.lowercased()))
    }

    private static let knownExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "py", "go", "rs", "java", "kt", "c", "h", "m", "mm", "cpp", "rb", "sh",
        "md", "json", "yml", "yaml", "toml", "plist", "html", "css", "scss", "sql", "txt", "lock", "xml", "vue", "php",
    ]
}

/// Marks every case-insensitive occurrence of `query` (in-session find).
func highlight(_ s: inout AttributedString, _ query: String) {
    let q = query.trimmingCharacters(in: .whitespaces)
    guard !q.isEmpty else { return }
    var start = s.startIndex
    while start < s.endIndex, let r = s[start...].range(of: q, options: .caseInsensitive) {
        s[r].backgroundColor = Theme.dotWarning.opacity(0.35)
        start = r.upperBound
    }
}

extension MarkdownBlock {
    /// The message as readable plain text: Markdown markers dropped, list markers and line breaks kept.
    /// For「选择文本」, where one selectable text spans the whole message.
    static func plainText(_ markdown: String) -> String {
        func inline(_ s: String) -> String {
            let a = InlineMarkdown.parse(s)
            return String(a.characters)
        }
        return parse(markdown).compactMap { block -> String? in
            switch block {
            case .heading(_, let s), .paragraph(let s), .quote(let s): inline(s)
            case .list(let items):
                items.map { String(repeating: "  ", count: $0.indent) + $0.marker + " " + inline($0.text) }.joined(separator: "\n")
            case .code(_, let code): code
            case .table(let rows, _): rows.map { $0.map(inline).joined(separator: "\t") }.joined(separator: "\n")
            case .rule: nil
            case .image(let alt, let url): alt.isEmpty ? url : alt
            case .visualization(let reference): reference.path
            }
        }
        .joined(separator: "\n\n")
    }
}
