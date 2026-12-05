#if os(macOS)
import AppKit
import PaseoKit
import SwiftUI

/// The table's geometry serves both layout and drawing. Pointer interaction affects only the selected row.
final class TableView: NSView, NSUserInterfaceValidations {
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
    var selectionChanged: ((Bool) -> Void)?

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
        if rowsChanged, let cell = anchor?.cell,
           cellText(cell, in: self.rows) != cellText(cell, in: rows) || !rows.contains(where: { $0.count > cell.column }) {
            setSelection(anchor: nil, focus: nil)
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
        let rows = geometry.rows(in: dirty)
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
        geometry.draw(in: context, rows: rows, aligns: aligns, palette: palette, scale: window?.backingScaleFactor ?? 1,
                      selectedCell: anchor?.cell, selection: selection, query: findQuery)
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

    func link(at point: CGPoint) -> URL? { geometry?.link(at: point, aligns: aligns) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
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

    func select(from start: CGPoint, to end: CGPoint) {
        let anchor = geometry?.position(at: start, aligns: aligns)
        let focus = anchor.flatMap { geometry?.position(at: end, aligns: aligns, in: $0.cell) }
        setSelection(anchor: anchor, focus: focus)
    }

    private func select(at point: CGPoint, wholeCell: Bool) {
        guard let geometry, let hit = geometry.position(at: point, aligns: aligns) else { return }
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

    private var selection: NSRange? {
        guard let anchor, let focus, anchor.index != focus.index else { return nil }
        return NSRange(location: min(anchor.index, focus.index), length: abs(focus.index - anchor.index))
    }

    private func setSelection(anchor: TableTextPosition?, focus: TableTextPosition?) {
        guard self.anchor != anchor || self.focus != focus else { return }
        if let previous = self.anchor?.cell, selection != nil { redraw(row: previous.row) }
        self.anchor = anchor
        self.focus = focus
        if let cell = anchor?.cell, selection != nil { redraw(row: cell.row) }
        let selecting = selection != nil
        if selecting != reportSelection {
            reportSelection = selecting
            // An update may clear a selection during layout. Report it after that pass.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reportSelection == selecting else { return }
                self.selectionChanged?(selecting)
            }
        }
    }

    private func redraw(row: Int) {
        guard let geometry, row + 1 < geometry.rowEdges.count else { return }
        let top = geometry.rowEdges[row]
        setNeedsDisplay(CGRect(x: 0, y: top, width: geometry.width, height: geometry.rowEdges[row + 1] - top))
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

    @objc func copy(_ sender: Any?) { copy(to: .general) }

    func copy(to pasteboard: NSPasteboard) {
        guard let text = selectedText() else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(copy(_:)) && selection != nil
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
    @Binding var selecting: Bool

    func makeNSView(context: Context) -> TableView { TableView() }

    func updateNSView(_ view: TableView, context: Context) {
        view.openLink = { openURL($0) }
        view.selectionChanged = { selecting = $0 }
        view.update(cache: cache, section: section, rows: rows, aligns: aligns,
                    palette: ReplyPalette.current(for: environment), query: findQuery)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: TableView, context: Context) -> CGSize? {
        if let width = proposal.width, width.isFinite {
            if width <= 0 { return .zero }
            return cache.tableGeometry(section: section, rows: rows, width: width).size
        }
        return cache.tableGeometry(section: section, rows: rows, width: nil).size
    }

}

struct DrawnMarkdownTable: View {
    let rows: [[String]]
    let aligns: [TextAlignment]
    let section: Int
    let cache: MarkdownRenderCache
    @State private var selecting = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Menu(copied ? "已复制" : "复制表格") {
                let columns = rows.map(\.count).max() ?? 0
                if !rows.isEmpty, columns > 0 {
                    let range = TableCellRange(anchor: .init(row: 0, column: 0),
                                               end: .init(row: rows.count - 1, column: columns - 1))
                    Button("复制为 Markdown") { Pasteboard.copy(range.markdown(from: rows)); copied = true }
                    Button("复制为表格") { TableClipboard.copyTSV(range.text(from: rows)); copied = true }
                }
            }
            .font(.ui(.caption))
            .buttonStyle(.borderless)

            NativeTable(rows: rows, aligns: aligns, section: section, cache: cache, selecting: $selecting)
                .preference(key: ReplySelectionPreference.self, value: selecting)
        }
        .onChange(of: rows) { copied = false }
    }
}
#endif
