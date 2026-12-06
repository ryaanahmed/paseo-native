#if os(macOS)
import AppKit
import CoreText
import PaseoKit
import SwiftUI

/// The table's geometry serves both layout and drawing. Pointer interaction affects only the selected rows.
/// Above the grid the view draws its copy line: a caption-size label that opens the copy menu.
final class TableView: NSView, NSUserInterfaceValidations {
    /// The copy line's height, and where the grid starts below it after the gap the line leaves.
    static let copyLineHeight: CGFloat = 16
    nonisolated static let gridTop: CGFloat = 22

    /// The view's size for a geometry: the copy line above the grid.
    nonisolated static func size(of geometry: TableGeometry) -> CGSize {
        CGSize(width: geometry.size.width, height: geometry.size.height + gridTop)
    }

    var coveredByTextSelection = false {
        didSet { if coveredByTextSelection != oldValue { needsDisplay = true } }
    }

    private(set) var geometry: TableGeometry?
    private var cache: MarkdownRenderCache?
    private var section = 0
    private var rows: [[String]] = []
    private var aligns: [TextAlignment] = []
    private var palette: ReplyPalette?
    private var fontSize: CGFloat = 0
    private var findQuery = ""
    private var anchor: TableTextPosition?
    private var focus: TableTextPosition?
    private var press: CGPoint?
    private var dragged = false
    private var linkTracking: NSTrackingArea?
    private var reportSelection = false
    var openLink: ((URL) -> Void)?
    var openInApp: ((URL) -> Void)?
    var selectionChanged: ((Bool) -> Void)?
    /// Where the table's copy actions write. A test gives it a private pasteboard.
    var pasteboard = NSPasteboard.general
    private var menuURL: URL?
    /// Set by a copy action; the copy line reads 已复制 until the rows or the selection change.
    private var copied = false

    #if DEBUG
    private(set) var tallestDirtyRect: CGFloat = 0
    private(set) var lastDrawnRows: Range<Int> = 0..<0
    private(set) var firstDrawnRows: Range<Int>?
    private(set) var firstDirtyRect: CGRect?
    #endif

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func update(cache: MarkdownRenderCache, section: Int, rows: [[String]], aligns: [TextAlignment], palette: ReplyPalette,
                query: String = "") {
        let fontSize = TableCellText.fontSize
        // A find query changes only what is drawn: the rows on screen are drawn again with its matches.
        let query = query.trimmingCharacters(in: .whitespaces)
        if findQuery != query {
            findQuery = query
            needsDisplay = true
        }
        let rowsChanged = self.rows != rows
        if rowsChanged, selectionTouchesAChangedCell(in: rows) { setSelection(anchor: nil, focus: nil) }
        if rowsChanged, copied {
            copied = false
            setNeedsDisplay(copyLineRect)
        }
        let changed = self.cache !== cache || self.section != section || rowsChanged || self.fontSize != fontSize
        if self.aligns != aligns || self.palette?.appearance != palette.appearance { needsDisplay = true }
        self.cache = cache
        self.section = section
        self.rows = rows
        self.aligns = aligns
        self.palette = palette
        self.fontSize = fontSize
        if changed { placeGeometry() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { placeGeometry() }
    }

    private func placeGeometry() {
        guard let cache, bounds.width > 0 else { return }
        let geometry = cache.tableGeometry(section: section, rows: rows, width: bounds.width)
        self.geometry = geometry
        if (linkTracking != nil) != geometry.hasLinks { updateTrackingAreas() }
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let geometry, let palette, let context = NSGraphicsContext.current?.cgContext else { return }
        let dirty = dirtyRect.intersection(visibleRect)
        if dirty.intersects(copyLineRect) { drawCopyLine(in: context, palette: palette) }
        let rows = geometry.rows(in: dirty.offsetBy(dx: 0, dy: -Self.gridTop))
        guard !rows.isEmpty else { return }
        #if DEBUG
        if firstDrawnRows == nil {
            firstDrawnRows = rows
            firstDirtyRect = dirtyRect
        }
        tallestDirtyRect = max(tallestDirtyRect, dirtyRect.height)
        lastDrawnRows = rows
        TimelineScrollMetrics.active?.count("tableCellDraw", rows.count * geometry.columns)
        #endif
        context.saveGState()
        context.translateBy(x: 0, y: Self.gridTop)
        geometry.draw(in: context, rows: rows, aligns: aligns, palette: palette, scale: window?.backingScaleFactor ?? 1,
                      selectedCell: anchor?.cell, selection: selection, selectedCells: selectedCells, query: findQuery)
        if coveredByTextSelection, let color = palette.color(Theme.textSelection)?.cgColor {
            context.setFillColor(color)
            context.fill(CGRect(origin: .zero, size: geometry.size).intersection(dirty.offsetBy(dx: 0, dy: -Self.gridTop)))
        }
        context.restoreGState()
    }

    // MARK: The copy line

    private var copyLineRect: CGRect { CGRect(x: 0, y: 0, width: bounds.width, height: Self.copyLineHeight) }

    /// What the copy line says: what its menu copies, or that a copy was made.
    var copyLabel: String {
        if copied { return String(localized: "已复制", bundle: AppBuild.resources) }
        if selectedCells != nil { return String(localized: "复制所选区域", bundle: AppBuild.resources) }
        return String(localized: "复制表格", bundle: AppBuild.resources)
    }

    /// Labels are shaped once per text and kept; the line says one of three things.
    private static var labelLines: [String: CTLine] = [:]

    private static func labelLine(_ text: String) -> CTLine {
        if let line = labelLines[text] { return line }
        let font = AppFont.platform(size: AppFont.size(of: .caption))
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        if labelLines.count >= 16 { labelLines.removeAll() }
        labelLines[text] = line
        return line
    }

    /// The label and its chevron: the part of the line a click opens the menu from.
    var copyLabelRect: CGRect {
        let width = CTLineGetTypographicBounds(Self.labelLine(copyLabel), nil, nil, nil)
        return CGRect(x: 0, y: 0, width: ceil(width) + 14, height: Self.copyLineHeight)
    }

    private func drawCopyLine(in context: CGContext, palette: ReplyPalette) {
        guard let color = palette.color(Theme.muted)?.cgColor else { return }
        let line = Self.labelLine(copyLabel)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        let scale = window?.backingScaleFactor ?? 1
        let baseline = (((Self.copyLineHeight - ascent - descent) / 2 + ascent) * scale).rounded() / scale
        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.setFillColor(color)
        context.textPosition = CGPoint(x: 0, y: baseline)
        CTLineDraw(line, context)

        // A small downward chevron after the label marks it as a menu.
        let middle = Self.copyLineHeight / 2
        let left = ceil(width) + 5
        context.setStrokeColor(color)
        context.setLineWidth(1.2)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.move(to: CGPoint(x: left, y: middle - 1.5))
        context.addLine(to: CGPoint(x: left + 3, y: middle + 1.5))
        context.addLine(to: CGPoint(x: left + 6, y: middle - 1.5))
        context.strokePath()
        context.restoreGState()
    }

    /// The copy line's menu: the selected cells or the whole table, as Markdown or tab-separated text.
    func copyMenu() -> NSMenu {
        let menu = NSMenu()
        addCopyItems(to: menu)
        return menu
    }

    private func showCopyMenu() {
        _ = copyMenu().popUp(positioning: nil, at: CGPoint(x: 0, y: Self.copyLineHeight + 2), in: self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let linkTracking { removeTrackingArea(linkTracking) }
        linkTracking = nil
        if geometry?.hasLinks == true {
            let tracking = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow],
                                          owner: self, userInfo: nil)
            addTrackingArea(tracking)
            linkTracking = tracking
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        (link(at: point) == nil ? NSCursor.arrow : NSCursor.pointingHand).set()
    }

    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }

    /// A point in the view's coordinates, in the grid's.
    private func gridPoint(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x, y: point.y - Self.gridTop) }

    func link(at point: CGPoint) -> URL? { geometry?.link(at: gridPoint(point), aligns: aligns) }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if point.y < Self.gridTop {
            press = nil
            if copyLabelRect.contains(point) { showCopyMenu() }
            return
        }
        window?.makeFirstResponder(self)
        press = point
        dragged = false
        select(from: point, to: point)
        if event.clickCount > 1 { select(at: point, wholeCell: event.clickCount > 2) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press else { return }
        dragged = true
        select(from: press, to: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        guard let press else { return }
        self.press = nil
        let point = convert(event.locationInWindow, from: nil)
        if !dragged, event.clickCount == 1, abs(press.x - point.x) <= 2, abs(press.y - point.y) <= 2,
           let link = link(at: point), link == self.link(at: press) { openLink?(link) }
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        press = nil
        setSelection(anchor: nil, focus: nil)
        return true
    }

    /// Inside the cell it started in, a drag selects text. Once it leaves that cell it selects the rectangle of
    /// cells from the first cell to the one under the pointer, or to the nearest cell when the pointer leaves the
    /// table.
    func select(from start: CGPoint, to end: CGPoint) {
        let start = gridPoint(start)
        let end = gridPoint(end)
        guard let geometry, let anchor = geometry.position(at: start, aligns: aligns),
              let last = geometry.rowEdges.last, let right = geometry.columnEdges.last else {
            setSelection(anchor: nil, focus: nil)
            return
        }
        let inside = CGPoint(x: min(max(end.x, 0), min(geometry.width, right) - 0.5), y: min(max(end.y, 0), last - 0.5))
        let cell = geometry.cell(at: inside) ?? anchor.cell
        let focus = cell == anchor.cell
            ? geometry.position(at: end, aligns: aligns, in: cell)
            : TableTextPosition(cell: cell, index: 0)
        setSelection(anchor: anchor, focus: focus)
    }

    private func select(at point: CGPoint, wholeCell: Bool) {
        guard let geometry, let hit = geometry.position(at: gridPoint(point), aligns: aligns) else { return }
        let text = geometry.cells[hit.cell.row * geometry.columns + hit.cell.column].text.string
        let string = text as NSString
        guard string.length > 0 else { return }
        var range = NSRange(location: 0, length: string.length)
        if !wholeCell {
            let index = min(hit.index, string.length - 1)
            range = string.rangeOfComposedCharacterSequence(at: index)
            text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) {
                _, word, _, stop in
                let candidate = NSRange(word, in: text)
                if NSLocationInRange(index, candidate) {
                    range = candidate
                    stop = true
                }
            }
        }
        setSelection(anchor: .init(cell: hit.cell, index: range.location), focus: .init(cell: hit.cell, index: NSMaxRange(range)))
    }

    /// Text selected inside one cell.
    private var selection: NSRange? {
        guard let anchor, let focus, anchor.cell == focus.cell, anchor.index != focus.index else { return nil }
        return NSRange(location: min(anchor.index, focus.index), length: abs(focus.index - anchor.index))
    }

    /// The rectangle of cells a drag that left its first cell selects.
    var selectedCells: TableCellRange? {
        guard let anchor, let focus, anchor.cell != focus.cell else { return nil }
        return TableCellRange(anchor: anchor.cell, end: focus.cell)
    }

    /// The rows the selection is drawn in.
    private var selectedRows: ClosedRange<Int>? {
        if let range = selectedCells { return range.rows }
        if selection != nil, let row = anchor?.cell.row { return row...row }
        return nil
    }

    private func setSelection(anchor: TableTextPosition?, focus: TableTextPosition?) {
        guard self.anchor != anchor || self.focus != focus else { return }
        let before = selectedRows
        let beforeColumns = selectedCells?.columns
        self.anchor = anchor
        self.focus = focus
        let after = selectedRows
        let afterColumns = selectedCells?.columns

        // A rectangle that kept its columns redraws only the rows it gained or lost. Both contain the first
        // cell's row, so they overlap and differ only at their ends.
        if let before, let after, beforeColumns != nil, beforeColumns == afterColumns {
            let tops = [before.lowerBound, after.lowerBound]
            let bottoms = [before.upperBound, after.upperBound]
            if tops[0] != tops[1] { redraw(rows: tops.min()!...(tops.max()! - 1)) }
            if bottoms[0] != bottoms[1] { redraw(rows: (bottoms.min()! + 1)...bottoms.max()!) }
        } else {
            if let before { redraw(rows: before) }
            if let after { redraw(rows: after) }
        }

        if copied || (beforeColumns != nil) != (afterColumns != nil) {
            copied = false
            setNeedsDisplay(copyLineRect)
        }

        let selecting = after != nil
        if selecting != reportSelection {
            reportSelection = selecting
            // An update may clear a selection during layout. Report it after that pass.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reportSelection == selecting else { return }
                self.selectionChanged?(selecting)
            }
        }
    }

    private func redraw(rows: ClosedRange<Int>) {
        guard let geometry, rows.upperBound + 1 < geometry.rowEdges.count else { return }
        let top = geometry.rowEdges[rows.lowerBound]
        setNeedsDisplay(CGRect(x: 0, y: Self.gridTop + top, width: geometry.width,
                               height: geometry.rowEdges[rows.upperBound + 1] - top))
    }

    /// Whether new rows change a cell the selection touches, or the number of columns.
    private func selectionTouchesAChangedCell(in rows: [[String]]) -> Bool {
        guard let anchor, let focus else { return false }
        let columns = { (rows: [[String]]) in rows.map(\.count).max() ?? 0 }
        if columns(self.rows) != columns(rows) { return true }
        let range = TableCellRange(anchor: anchor.cell, end: focus.cell)
        for row in range.rows {
            for column in range.columns {
                let cell = TableCellPosition(row: row, column: column)
                if cellText(cell, in: self.rows) != cellText(cell, in: rows) { return true }
            }
        }
        return false
    }

    private func cellText(_ cell: TableCellPosition, in rows: [[String]]) -> String? {
        guard rows.indices.contains(cell.row) else { return nil }
        return rows[cell.row].indices.contains(cell.column) ? rows[cell.row][cell.column] : ""
    }

    func selectedText() -> String? {
        guard let selection, let cell = anchor?.cell, let geometry else { return nil }
        let index = cell.row * geometry.columns + cell.column
        guard cell.column < geometry.columns, geometry.cells.indices.contains(index) else { return nil }
        let string = geometry.cells[index].text.string as NSString
        guard NSMaxRange(selection) <= string.length else { return nil }
        return string.substring(with: selection)
    }

    @objc func copy(_ sender: Any?) { copy(to: pasteboard) }

    /// Writes the selected cells as tab-separated text, or the selected text.
    func copy(to pasteboard: NSPasteboard) {
        if let range = selectedCells {
            TableClipboard.copyTSV(range.text(from: rows), to: pasteboard)
            return
        }
        guard let text = selectedText() else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// The cells the copy actions take: the selected cells, or else the whole table.
    private var copiedCells: TableCellRange? {
        if let selectedCells { return selectedCells }
        let columns = rows.map(\.count).max() ?? 0
        guard !rows.isEmpty, columns > 0 else { return nil }
        return TableCellRange(anchor: .init(row: 0, column: 0), end: .init(row: rows.count - 1, column: columns - 1))
    }

    @objc func copyMarkdown(_ sender: Any?) {
        guard let range = copiedCells else { return }
        pasteboard.clearContents()
        pasteboard.setString(range.markdown(from: rows), forType: .string)
        showCopied()
    }

    @objc func copyTabSeparated(_ sender: Any?) {
        guard let range = copiedCells else { return }
        TableClipboard.copyTSV(range.text(from: rows), to: pasteboard)
        showCopied()
    }

    private func showCopied() {
        copied = true
        setNeedsDisplay(copyLineRect)
    }

    // The menu is built when the right button is pressed, so it costs nothing before that.
    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu(at: convert(event.locationInWindow, from: nil))
    }

    /// A web link under the point offers what a link in reply text offers; selected text offers a copy; the
    /// table's copy actions close the menu.
    func contextMenu(at point: CGPoint) -> NSMenu {
        let menu = NSMenu()
        menuURL = nil
        guard point.y >= Self.gridTop else {
            addCopyItems(to: menu)
            return menu
        }
        if let url = link(at: point), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            menuURL = url
            if openInApp != nil {
                menu.addItem(menuItem(String(localized: "应用内打开", bundle: AppBuild.resources), #selector(openMenuLinkInApp)))
            }
            menu.addItem(menuItem(String(localized: "默认浏览器打开", bundle: AppBuild.resources), #selector(openMenuLinkExternally)))
            menu.addItem(menuItem(String(localized: "复制链接", bundle: AppBuild.resources), #selector(copyMenuLink)))
            menu.addItem(.separator())
        }
        if selection != nil {
            menu.addItem(menuItem(String(localized: "复制", bundle: AppBuild.resources), #selector(copy(_:))))
        }
        addCopyItems(to: menu)
        return menu
    }

    private func addCopyItems(to menu: NSMenu) {
        guard copiedCells != nil else { return }
        menu.addItem(menuItem(String(localized: "复制为 Markdown", bundle: AppBuild.resources), #selector(copyMarkdown(_:))))
        menu.addItem(menuItem(String(localized: "复制为表格", bundle: AppBuild.resources), #selector(copyTabSeparated(_:))))
    }

    private func menuItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func openMenuLinkInApp() { if let menuURL { openInApp?(menuURL) } }
    @objc private func openMenuLinkExternally() { if let menuURL { NSWorkspace.shared.open(menuURL) } }
    @objc private func copyMenuLink() {
        guard let menuURL else { return }
        pasteboard.clearContents()
        pasteboard.setString(menuURL.absoluteString, forType: .string)
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        guard let action = item.action else { return false }
        switch action {
        case #selector(copy(_:)): return selection != nil || selectedCells != nil
        case #selector(copyMarkdown(_:)), #selector(copyTabSeparated(_:)): return copiedCells != nil
        case #selector(openMenuLinkInApp): return menuURL != nil && openInApp != nil
        case #selector(openMenuLinkExternally), #selector(copyMenuLink): return menuURL != nil
        default: return false
        }
    }
}

struct NativeTable: NSViewRepresentable {
    let rows: [[String]]
    let aligns: [TextAlignment]
    let section: Int
    let cache: MarkdownRenderCache
    @Environment(\.self) private var environment
    @Environment(\.openURL) private var openURL
    @Environment(\.findQuery) private var findQuery
    @Environment(\.linkActions) private var links
    @Binding var selecting: Bool

    func makeNSView(context: Context) -> TableView { TableView() }

    func updateNSView(_ view: TableView, context: Context) {
        view.openLink = { openURL($0) }
        view.openInApp = links?.openInApp
        view.selectionChanged = { selecting = $0 }
        view.update(cache: cache, section: section, rows: rows, aligns: aligns,
                    palette: ReplyPalette.current(for: environment), query: findQuery)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: TableView, context: Context) -> CGSize? {
        if let width = proposal.width, width.isFinite {
            if width <= 0 { return .zero }
            return TableView.size(of: cache.tableGeometry(section: section, rows: rows, width: width))
        }
        return TableView.size(of: cache.tableGeometry(section: section, rows: rows, width: nil))
    }

}

struct DrawnMarkdownTable: View {
    let rows: [[String]]
    let aligns: [TextAlignment]
    let section: Int
    let cache: MarkdownRenderCache
    @State private var selecting = false

    var body: some View {
        NativeTable(rows: rows, aligns: aligns, section: section, cache: cache, selecting: $selecting)
            .preference(key: ReplySelectionPreference.self, value: selecting)
    }
}
#endif
