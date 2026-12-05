import AppKit
import CoreText
import Darwin
import SwiftUI
import Testing
@testable import PaseoUI

@Suite(.serialized) @MainActor struct TableViewTests {
    @Test func mountsOneViewAtItsGeometrysHeight() async throws {
        let mount = TableTestMount(width: 360, height: 400)
        defer { mount.close() }
        let text = "| Name | Description |\n| --- | --- |\n| Alpha | A sentence that fits in the table. |"
        mount.show(MarkdownView(text: text))
        await mount.layout()
        let table = try #require(onlyTable(in: mount.view))
        let geometry = try #require(table.geometry)
        #expect(geometry.columns == 2)
        #expect(geometry.rowEdges.count == 3)
        #expect(table.bounds.size == TableView.size(of: geometry))
        #expect(table.subviews.isEmpty)

        // The existing column minimum can extend beyond a narrow pane. The view clips at the offered width.
        mount.view.setFrameSize(CGSize(width: 100, height: 400))
        await mount.layout()
        let narrow = try #require(table.geometry)
        #expect(narrow.width == 100)
        #expect(table.bounds.size == TableView.size(of: narrow))
        #expect(narrow.columnEdges.last ?? 0 > narrow.width)
    }

    @Test func drawsOnlyTheRowsInTheDirtyRectangle() async throws {
        let mount = TableTestMount(width: 360, height: 800)
        defer { mount.close() }
        mount.show(MarkdownView(text: studyTable(columns: 4, rows: 10)))
        await mount.layout()
        let table = try #require(onlyTable(in: mount.view))
        let geometry = try #require(table.geometry)
        let dirty = geometry.rect(of: .init(row: 3, column: 0)).insetBy(dx: 0, dy: 1).offsetBy(dx: 0, dy: TableView.gridTop)
        _ = try tableBitmap(table, geometry: geometry, paper: .white, dirty: dirty)
        #expect(table.lastDrawnRows == 3..<4)
    }

    @Test func linkUnderAClickIsOpened() async throws {
        let mount = TableTestMount(width: 500, height: 300)
        defer { mount.close() }
        let text = "| Links |\n| --- |\n| See [the guide](https://example.com/guide) today. |"
        var opened: [URL] = []
        mount.show(MarkdownView(text: text).environment(\.openURL, OpenURLAction { url in
            opened.append(url)
            return .handled
        }))
        await mount.layout()
        let table = try #require(onlyTable(in: mount.view))
        let point = try textPoint(table, row: 1, at: 6)
        let expected = URL(string: "https://example.com/guide")
        #expect(table.link(at: point) == expected)
        try send(.leftMouseDown, at: point, to: table)
        try send(.leftMouseUp, at: point, to: table)
        #expect(opened == expected.map { [$0] })

        try send(.leftMouseDown, at: point, to: table)
        try send(.leftMouseDragged, at: textPoint(table, row: 1, at: 10), to: table)
        try send(.leftMouseUp, at: point, to: table)
        #expect(opened.count == 1)
    }

    @Test func dragSelectsTextAndCopyWritesIt() async throws {
        let mount = TableTestMount(width: 360, height: 300)
        defer { mount.close() }
        var reported = false
        mount.show(MarkdownView(text: "| Head |\n| --- |\n| alpha beta gamma |")
            .onPreferenceChange(ReplySelectionPreference.self) { reported = $0 })
        await mount.layout()
        let table = try #require(onlyTable(in: mount.view))
        let start = try textPoint(table, row: 1, at: 6)
        let finish = try textPoint(table, row: 1, at: 10)
        table.select(from: start, to: finish)
        #expect(table.selectedText() == "beta")

        try send(.leftMouseDown, at: start, to: table)
        try send(.leftMouseDragged, at: finish, to: table)
        try send(.leftMouseUp, at: finish, to: table)
        await mount.layout()
        #expect(table.window?.firstResponder === table)
        #expect(reported)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        table.copy(to: pasteboard)
        #expect(pasteboard.string(forType: .string) == "beta")

        try send(.leftMouseDown, at: textPoint(table, row: 1, at: 8), to: table, clicks: 2)
        #expect(table.selectedText() == "beta")
        try send(.leftMouseDown, at: start, to: table, clicks: 3)
        #expect(table.selectedText() == "alpha beta gamma")
        table.window?.makeFirstResponder(nil)
        await mount.layout()
        #expect(table.selectedText() == nil)
        #expect(!reported)
    }

    @Test func copyValidatesOnlyWithASelection() async throws {
        let mount = TableTestMount(width: 360, height: 300)
        defer { mount.close() }
        mount.show(MarkdownView(text: "| Select a word |\n| --- |"))
        await mount.layout()
        let table = try #require(onlyTable(in: mount.view))
        let copy = NSMenuItem(title: "", action: #selector(TableView.copy(_:)), keyEquivalent: "")
        #expect(!table.validateUserInterfaceItem(copy))
        let start = try textPoint(table, row: 0, at: 0)
        table.select(from: start, to: try textPoint(table, row: 0, at: 6))
        #expect(table.validateUserInterfaceItem(copy))
        table.select(from: start, to: start)
        #expect(!table.validateUserInterfaceItem(copy))
    }

    @Test func appearanceChangeShapesNothing() async throws {
        let mount = TableTestMount(width: 812, height: 1400)
        defer { mount.close() }
        let text = tableFrameFixture()
        mount.show(MarkdownView(text: text), scheme: .light)
        await mount.layout()
        let before = tableViews(in: mount.view)
        #expect(before.count == 2)
        let light = try mount.png()
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        mount.show(MarkdownView(text: text), scheme: .dark)
        await mount.layout()
        let dark = try mount.png()
        #expect(tableViews(in: mount.view).map(ObjectIdentifier.init) == before.map(ObjectIdentifier.init))
        #expect(light != dark)
        #expect(metrics.count(of: "tableGeometry") == 0)
        #expect(metrics.count(of: "tableCellShape") == 0)
        #expect(metrics.count(of: "tableCellBreak") == 0)
    }

    @Test(arguments: [ColorScheme.light, .dark]) func drawsBordersHeaderAndTextWhereTheGeometrySays(scheme: ColorScheme) async throws {
        let mount = TableTestMount(width: 812, height: 1500)
        defer { mount.close() }
        let text = tableFrameFixture()
        let gridMount = TableTestMount(width: 812, height: 1500)
        defer { gridMount.close() }
        MarkdownView.useTableGrid = true
        defer { MarkdownView.useTableGrid = false }
        gridMount.show(MarkdownView(text: text), scheme: scheme)
        await gridMount.layout()
        let name = scheme == .light ? "light" : "dark"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("paseo-tablebuild", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try gridMount.png().write(to: folder.appendingPathComponent("\(name)-grid.png"))
        MarkdownView.useTableGrid = false
        mount.show(MarkdownView(text: text), scheme: scheme)
        await mount.layout()
        try mount.png().write(to: folder.appendingPathComponent("\(name)-drawn.png"))
        print("DRAWN TABLE PICTURES \(folder.path)")
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        let palette = ReplyPalette.current(for: environment)
        let paper = ReplyPalette.resolve(Theme.surface0, in: environment)
        let tables = tableViews(in: mount.view)
        #expect(tables.count == 2)
        for table in tables {
            let geometry = try #require(table.geometry)
            let bitmap = try tableBitmap(table, geometry: geometry, paper: paper)
            try checkPixels(bitmap, geometry: geometry, palette: palette, paper: paper)
        }
    }

    @Test func findQueryFillsItsMatches() async throws {
        let mount = TableTestMount(width: 500, height: 300)
        defer { mount.close() }
        let text = "| Name | Note |\n| --- | --- |\n| alpha | Beta then beta again |\n| gamma | no match here |"
        mount.show(MarkdownView(text: text).environment(\.findQuery, " beta "))
        await mount.layout()
        let table = try #require(onlyTable(in: mount.view))
        let geometry = try #require(table.geometry)

        // The rectangles cover each match's characters, found trimmed and case-insensitive.
        let cell = TableCellPosition(row: 1, column: 1)
        let rects = geometry.matches(of: " beta ", in: cell)
        let line = try #require(geometry.lines[1 * geometry.columns + 1].first)
        let left = geometry.rect(of: cell).minX + 12
        #expect(rects.count == 2)
        for (rect, index) in zip(rects, [0, 10]) {
            #expect(abs(rect.minX - (left + CTLineGetOffsetForStringIndex(line.line, index, nil))) < 0.01)
            #expect(abs(rect.maxX - (left + CTLineGetOffsetForStringIndex(line.line, index + 4, nil))) < 0.01)
            #expect(rect.height == geometry.lineHeight)
        }
        #expect(geometry.matches(of: "beta", in: .init(row: 2, column: 1)).isEmpty)
        #expect(geometry.matches(of: "  ", in: cell).isEmpty)

        // Against the same table drawn without a query, only pixels inside the matches change.
        var environment = EnvironmentValues()
        environment.colorScheme = .light
        let paper = ReplyPalette.resolve(Theme.surface0, in: environment)
        let found = try tableBitmap(table, geometry: geometry, paper: paper)
        mount.show(MarkdownView(text: text).environment(\.findQuery, ""))
        await mount.layout()
        #expect(onlyTable(in: mount.view) === table)
        let plain = try tableBitmap(table, geometry: geometry, paper: paper)
        let changed = try changedPixels(found, plain)
        let outside = changed.filter { point in !rects.contains { $0.insetBy(dx: -1, dy: -1).contains(point) } }
        #expect(outside.isEmpty, "changed pixels outside the matches: \(outside.prefix(5))")
        for rect in rects {
            let inside = changed.filter { rect.contains($0) }.count
            // Glyph pixels inside a match draw the same with or without the fill behind them.
            #expect(Double(inside) > 0.3 * Double(rect.width * rect.height), "match \(rect) filled \(inside) pixels")
        }
    }

    @Test func findQueryShapesAndBreaksNothing() async throws {
        let mount = TableTestMount(width: 812, height: 700)
        defer { mount.close() }
        let text = studyTable(columns: 8, rows: 60)
        mount.show(MarkdownView(text: text).environment(\.findQuery, ""))
        await mount.layout()
        _ = try mount.png()
        let before = try #require(onlyTable(in: mount.view))
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        mount.show(MarkdownView(text: text).environment(\.findQuery, "cursor"))
        await mount.layout()
        _ = try mount.png()
        mount.show(MarkdownView(text: text).environment(\.findQuery, ""))
        await mount.layout()
        _ = try mount.png()
        print("TABLEFIND \(metrics.summary)")
        #expect(onlyTable(in: mount.view) === before)
        #expect(metrics.count(of: "tableGeometry") == 0)
        #expect(metrics.count(of: "tableCellShape") == 0)
        #expect(metrics.count(of: "tableCellBreak") == 0)
        #expect(metrics.count(of: "markdownTextBody") == 0)
        #expect(metrics.count(of: "tableCellDraw") > 0)
    }

    @Test func menuOverAWebLinkOffersItsThreeActions() async throws {
        let mount = TableTestMount(width: 500, height: 300)
        defer { mount.close() }
        let text = "| Links |\n| --- |\n| See [the guide](https://example.com/guide) or `Sources/App.swift` today. |"
        var inApp: [URL] = []
        let links = LinkActions(open: OpenURLAction { _ in .handled }, openInApp: { inApp.append($0) })
        mount.show(MarkdownView(text: text).linkActions(links))
        await mount.layout()
        let table = try #require(onlyTable(in: mount.view))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        table.pasteboard = pasteboard
        let guide = try #require(URL(string: "https://example.com/guide"))

        let menu = try #require(table.menu(for: rightClick(at: textPoint(table, row: 1, at: 6), in: table)))
        #expect(menu.items.map(\.title) == ["应用内打开", "默认浏览器打开", "复制链接", "", "复制为 Markdown", "复制为表格"])
        for item in menu.items where !item.isSeparatorItem {
            #expect(item.target === table)
            #expect(table.validateUserInterfaceItem(item), "\(item.title) is enabled")
        }
        menu.performActionForItem(at: 0)
        #expect(inApp == [guide])
        menu.performActionForItem(at: 2)
        #expect(pasteboard.string(forType: .string) == guide.absoluteString)

        // A file link and plain text offer only the table's copy actions.
        let geometry = try #require(table.geometry)
        let file = (geometry.cells[1].text.string as NSString).range(of: "Sources").location
        for point in [try textPoint(table, row: 1, at: file + 2), try textPoint(table, row: 0, at: 1)] {
            let plain = try #require(table.menu(for: rightClick(at: point, in: table)))
            #expect(plain.items.map(\.title) == ["复制为 Markdown", "复制为表格"])
        }
    }

    @Test func menuOffersCopyForTheSelectionOrTheTable() async throws {
        let mount = TableTestMount(width: 500, height: 300)
        defer { mount.close() }
        mount.show(MarkdownView(text: "| Head | Other |\n| --- | --- |\n| alpha beta | gamma |"))
        await mount.layout()
        let table = try #require(onlyTable(in: mount.view))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        table.pasteboard = pasteboard
        let start = try textPoint(table, row: 1, at: 0)

        let whole = try #require(table.menu(for: rightClick(at: start, in: table)))
        #expect(whole.items.map(\.title) == ["复制为 Markdown", "复制为表格"])
        whole.performActionForItem(at: 0)
        #expect(pasteboard.string(forType: .string) == "| Head | Other |\n| --- | --- |\n| alpha beta | gamma |")
        whole.performActionForItem(at: 1)
        #expect(pasteboard.string(forType: .string) == "Head\tOther\nalpha beta\tgamma")
        #expect(pasteboard.string(forType: .init(TableClipboard.tsvType)) == "Head\tOther\nalpha beta\tgamma")

        table.select(from: start, to: try textPoint(table, row: 1, at: 5))
        let selected = try #require(table.menu(for: rightClick(at: start, in: table)))
        #expect(selected.items.map(\.title) == ["复制", "复制为 Markdown", "复制为表格"])
        #expect(table.validateUserInterfaceItem(selected.items[0]))
        selected.performActionForItem(at: 0)
        #expect(pasteboard.string(forType: .string) == "alpha")
    }

    @Test func dragAcrossCellsSelectsTheirRectangle() async throws {
        let mount = TableTestMount(width: 500, height: 400)
        defer { mount.close() }
        var reported = false
        mount.show(MarkdownView(text: rangeTable).onPreferenceChange(ReplySelectionPreference.self) { reported = $0 })
        await mount.layout()
        let table = try #require(onlyTable(in: mount.view))
        let geometry = try #require(table.geometry)
        let copy = NSMenuItem(title: "", action: #selector(TableView.copy(_:)), keyEquivalent: "")
        func middle(_ row: Int, _ column: Int) -> CGPoint {
            let rect = geometry.rect(of: .init(row: row, column: column))
            return CGPoint(x: rect.midX, y: TableView.gridTop + rect.midY)
        }

        // Inside its first cell a drag selects text; past that cell it selects the rectangle to the pointer.
        try send(.leftMouseDown, at: textPoint(table, row: 1, at: 0), to: table)
        try send(.leftMouseDragged, at: middle(1, 0), to: table)
        #expect(table.selectedCells == nil)
        try send(.leftMouseDragged, at: middle(2, 1), to: table)
        #expect(table.selectedCells == TableCellRange(anchor: .init(row: 1, column: 0), end: .init(row: 2, column: 1)))
        #expect(table.selectedText() == nil)
        #expect(table.validateUserInterfaceItem(copy))

        // Past the table's edge it selects to the nearest cell, and back in its first cell it selects text again.
        try send(.leftMouseDragged, at: CGPoint(x: geometry.width + 40, y: geometry.size.height + 40), to: table)
        #expect(table.selectedCells == TableCellRange(anchor: .init(row: 1, column: 0), end: .init(row: 3, column: 2)))
        try send(.leftMouseDragged, at: CGPoint(x: -20, y: -20), to: table)
        #expect(table.selectedCells == TableCellRange(anchor: .init(row: 1, column: 0), end: .init(row: 0, column: 0)))
        try send(.leftMouseDragged, at: middle(2, 1), to: table)
        try send(.leftMouseUp, at: middle(2, 1), to: table)
        await mount.layout()
        #expect(reported)

        // The selected cells are filled; nothing outside them changes.
        var environment = EnvironmentValues()
        environment.colorScheme = .light
        let paper = ReplyPalette.resolve(Theme.surface0, in: environment)
        let selected = try tableBitmap(table, geometry: geometry, paper: paper)
        let area = geometry.rect(of: .init(row: 1, column: 0)).union(geometry.rect(of: .init(row: 2, column: 1)))
        table.window?.makeFirstResponder(nil)
        await mount.layout()
        #expect(table.selectedCells == nil)
        #expect(!reported)
        let plain = try tableBitmap(table, geometry: geometry, paper: paper)
        let changed = try changedPixels(selected, plain)
        #expect(changed.allSatisfy { area.contains($0) }, "changed pixels outside the selected cells")
        for row in 1...2 {
            for column in 0...1 {
                let corner = geometry.rect(of: .init(row: row, column: column)).origin
                #expect(changed.contains(CGPoint(x: corner.x + 4.5, y: corner.y + 4.5)), "cell \(row),\(column) is filled")
            }
        }
    }

    @Test func rangeCopiesAsTabSeparatedText() async throws {
        let mount = TableTestMount(width: 500, height: 400)
        defer { mount.close() }
        mount.show(MarkdownView(text: rangeTable))
        await mount.layout()
        let table = try #require(onlyTable(in: mount.view))
        let geometry = try #require(table.geometry)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        table.pasteboard = pasteboard
        func middle(_ row: Int, _ column: Int) -> CGPoint {
            let rect = geometry.rect(of: .init(row: row, column: column))
            return CGPoint(x: rect.midX, y: TableView.gridTop + rect.midY)
        }

        table.select(from: middle(2, 1), to: middle(1, 0))
        table.copy(nil)
        #expect(pasteboard.string(forType: .string) == "a\tb\nd\te")
        #expect(pasteboard.string(forType: .init(TableClipboard.tsvType)) == "a\tb\nd\te")
        let menu = try #require(table.menu(for: rightClick(at: middle(1, 0), in: table)))
        #expect(menu.items.map(\.title) == ["复制为 Markdown", "复制为表格"])
        menu.performActionForItem(at: 0)
        #expect(pasteboard.string(forType: .string) == "| a | b |\n| --- | --- |\n| d | e |")

        // A new row leaves the selection; a change to a selected cell clears it.
        mount.show(MarkdownView(text: rangeTable + "\n| j | k | l |"))
        await mount.layout()
        #expect(table.selectedCells != nil)
        mount.show(MarkdownView(text: rangeTable.replacingOccurrences(of: "| d |", with: "| D |") + "\n| j | k | l |"))
        await mount.layout()
        #expect(table.selectedCells == nil)
    }

    @Test func copyLineOpensTheCopyMenu() async throws {
        let mount = TableTestMount(width: 500, height: 400)
        defer { mount.close() }
        mount.show(MarkdownView(text: rangeTable))
        await mount.layout()
        let table = try #require(onlyTable(in: mount.view))
        let geometry = try #require(table.geometry)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        table.pasteboard = pasteboard

        // A press on the label opens the menu; the grid below starts after the line and its gap.
        #expect(table.copyLabel == "复制表格")
        #expect(table.copyLabelRect.contains(CGPoint(x: 4, y: TableView.copyLineHeight / 2)))
        #expect(!table.copyLabelRect.contains(CGPoint(x: 4, y: TableView.gridTop + 4)))
        #expect(table.bounds.height == geometry.size.height + TableView.gridTop)

        let whole = table.copyMenu()
        #expect(whole.items.map(\.title) == ["复制为 Markdown", "复制为表格"])
        whole.performActionForItem(at: 1)
        #expect(pasteboard.string(forType: .string) == "H1\tH2\tH3\na\tb\tc\nd\te\tf\ng\th\ti")
        #expect(table.copyLabel == "已复制")

        // With cells selected the line names them and its menu copies them.
        func middle(_ row: Int, _ column: Int) -> CGPoint {
            let rect = geometry.rect(of: .init(row: row, column: column))
            return CGPoint(x: rect.midX, y: TableView.gridTop + rect.midY)
        }
        table.select(from: middle(1, 0), to: middle(2, 1))
        #expect(table.copyLabel == "复制所选区域")
        table.copyMenu().performActionForItem(at: 0)
        #expect(pasteboard.string(forType: .string) == "| a | b |\n| --- | --- |\n| d | e |")
        let lineMenu = try #require(table.menu(for: rightClick(at: CGPoint(x: 4, y: 8), in: table)))
        #expect(lineMenu.items.map(\.title) == ["复制为 Markdown", "复制为表格"])

        // The line draws ink in its label and chevron and nowhere else.
        table.select(from: middle(1, 0), to: middle(1, 0))
        var environment = EnvironmentValues()
        environment.colorScheme = .light
        let paper = ReplyPalette.resolve(Theme.surface0, in: environment)
        let line = try lineBitmap(table, paper: paper)
        let bytes = try #require(line.data).assumingMemoryBound(to: UInt8.self)
        let label = table.copyLabelRect
        let expectedPaper = try #require(paper.usingColorSpace(.sRGB))
        var inside = 0
        var outside = 0
        for y in 0..<line.height {
            for x in 0..<line.width {
                let pixel = bytes + y * line.bytesPerRow + x * 4
                let ink = abs(Int(pixel[0]) - Int(expectedPaper.redComponent * 255)) > 8
                    || abs(Int(pixel[2]) - Int(expectedPaper.blueComponent * 255)) > 8
                guard ink else { continue }
                if label.contains(CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)) { inside += 1 } else { outside += 1 }
            }
        }
        #expect(inside > 20)
        #expect(outside == 0)
    }

    /// Pictures of the copy line over a table with cells selected, for the handoff.
    @Test(arguments: [ColorScheme.light, .dark]) func copyLineAndSelectedCellsPictures(scheme: ColorScheme) async throws {
        let mount = TableTestMount(width: 520, height: 230)
        defer { mount.close() }
        let text = "| Step | Owner | Status |\n| --- | --- | --- |\n| Geometry | Engine | **done** |\n"
            + "| Cache | Engine | done |\n| View | App | in review |\n| Switch | App | pending |"
        mount.show(MarkdownView(text: text), scheme: scheme)
        await mount.layout()
        let table = try #require(onlyTable(in: mount.view))
        let geometry = try #require(table.geometry)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("paseo-tablerest", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = scheme == .light ? "light" : "dark"
        try mount.png().write(to: folder.appendingPathComponent("\(name)-copy-line.png"))
        let first = geometry.rect(of: .init(row: 1, column: 1))
        let last = geometry.rect(of: .init(row: 3, column: 2))
        table.select(from: CGPoint(x: first.midX, y: TableView.gridTop + first.midY),
                     to: CGPoint(x: last.midX, y: TableView.gridTop + last.midY))
        try mount.png().write(to: folder.appendingPathComponent("\(name)-selected-cells.png"))
        print("TABLE COPY LINE PICTURES \(folder.path)")
        #expect(table.selectedCells == TableCellRange(anchor: .init(row: 1, column: 1), end: .init(row: 3, column: 2)))
    }

    private var rangeTable: String {
        "| H1 | H2 | H3 |\n| --- | --- | --- |\n| a | **b** | c |\n| d | e | f |\n| g | h | i |"
    }

    @Test func tallTableMemory() async throws {
        let mount = TableTestMount(width: 812, height: 1000)
        defer { mount.close() }
        let baseline = footprintMB()
        mount.show(MarkdownView(text: studyTable(columns: 8, rows: 200)))
        await mount.layout()
        _ = try mount.png()
        let table = try #require(onlyTable(in: mount.view))
        let geometry = try #require(table.geometry)
        let after = footprintMB()
        #expect(baseline > 0 && after > 0)
        let growth = after - baseline
        print("TABLEMEM height=\(geometry.size.height) dirty=\(table.tallestDirtyRect) rows=\(table.lastDrawnRows) addedMiB=\(growth)")
        #expect(geometry.size.height > 10_000)
        #expect(table.tallestDirtyRect > 0 && table.tallestDirtyRect <= 1000)
        #expect(table.lastDrawnRows.count < 30)
        #expect(growth < 120)
    }

    private func textPoint(_ table: TableView, row: Int, at index: Int) throws -> CGPoint {
        let geometry = try #require(table.geometry)
        let line = try #require(geometry.lines[row * geometry.columns].first)
        let x = CTLineGetOffsetForStringIndex(line.line, index, nil)
        let cell = geometry.rect(of: .init(row: row, column: 0))
        return CGPoint(x: cell.minX + 12 + x + 0.1, y: TableView.gridTop + cell.midY)
    }

    private func rightClick(at point: CGPoint, in table: TableView) throws -> NSEvent {
        let window = try #require(table.window)
        return try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: table.convert(point, to: nil),
                                               modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func send(_ type: NSEvent.EventType, at point: CGPoint, to table: TableView, clicks: Int = 1) throws {
        let window = try #require(table.window)
        let location = table.convert(point, to: nil)
        if type == .leftMouseDown {
            let root = try #require(window.contentView)
            let hit = root.hitTest(root.superview?.convert(location, from: nil) ?? location)
            #expect(hit === table, "The window routes this press to the table")
        }
        let event = try #require(NSEvent.mouseEvent(with: type, location: location,
                                                   modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                   context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
        switch type {
        case .leftMouseDown: table.mouseDown(with: event)
        case .leftMouseDragged: table.mouseDragged(with: event)
        case .leftMouseUp: table.mouseUp(with: event)
        default: Issue.record("Expected a left mouse event")
        }
    }

    private func tableBitmap(_ table: TableView, geometry: TableGeometry, paper: NSColor,
                             dirty: CGRect? = nil) throws -> CGContext {
        let size = geometry.size
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                            bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        // The bitmap holds the grid alone, in the geometry's coordinates; the copy line above it falls outside.
        context.translateBy(x: 0, y: -TableView.gridTop)
        context.setFillColor(paper.cgColor)
        context.fill(table.bounds)
        // Draw through the production view, with a one-point-per-pixel buffer for exact edge samples.
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        table.draw(dirty ?? table.bounds)
        return context
    }

    /// The pixel centres, in the table's coordinates, where two bitmaps of the same size differ.
    private func changedPixels(_ a: CGContext, _ b: CGContext) throws -> [CGPoint] {
        #expect(a.width == b.width && a.height == b.height)
        let first = try #require(a.data).assumingMemoryBound(to: UInt8.self)
        let second = try #require(b.data).assumingMemoryBound(to: UInt8.self)
        var points: [CGPoint] = []
        for y in 0..<min(a.height, b.height) {
            for x in 0..<min(a.width, b.width) {
                let p = first + y * a.bytesPerRow + x * 4
                let q = second + y * b.bytesPerRow + x * 4
                if (0..<3).contains(where: { abs(Int(p[$0]) - Int(q[$0])) > 2 }) {
                    points.append(CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5))
                }
            }
        }
        return points
    }

    /// The copy line alone, one point per pixel.
    private func lineBitmap(_ table: TableView, paper: NSColor) throws -> CGContext {
        let width = Int(table.bounds.width)
        let height = Int(TableView.copyLineHeight)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(paper.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        table.draw(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        return context
    }

    private func checkPixels(_ bitmap: CGContext, geometry: TableGeometry, palette: ReplyPalette, paper: NSColor) throws {
        let colorSpace = try #require(bitmap.colorSpace)
        let bytes = try #require(bitmap.data).assumingMemoryBound(to: UInt8.self)
        func rgb(_ color: NSColor) throws -> (Int, Int, Int) {
            let converted = try #require(color.cgColor.converted(to: colorSpace, intent: .defaultIntent, options: nil))
            let components = try #require(converted.components)
            return (Int((components[0] * 255).rounded()), Int((components[1] * 255).rounded()), Int((components[2] * 255).rounded()))
        }
        let border = try rgb(#require(palette.color(Theme.border)))
        let header = try rgb(#require(palette.color(Theme.surface2)))
        let paper = try rgb(paper)
        func similar(_ x: Int, _ y: Int, _ color: (Int, Int, Int)) -> Bool {
            let pixel = bytes + y * bitmap.bytesPerRow + x * 4
            return abs(Int(pixel[0]) - color.0) + abs(Int(pixel[1]) - color.1) + abs(Int(pixel[2]) - color.2) <= 3
        }
        for edge in geometry.rowEdges {
            #expect(similar(20, max(0, Int(edge) - 1), border), "row edge \(edge)")
        }
        for edge in geometry.columnEdges {
            #expect(similar(max(0, Int(edge) - 1), 12, border), "column edge \(edge)")
        }
        #expect(similar(20, 4, header))
        for row in 0..<(geometry.rowEdges.count - 1) {
            for column in 0..<geometry.columns {
                let rect = geometry.rect(of: .init(row: row, column: column))
                let padded = rect.insetBy(dx: 12, dy: 8)
                let background = row == 0 ? header : paper
                var inside = 0
                var outside = 0
                for y in (Int(rect.minY) + 2)..<(Int(rect.maxY) - 2) {
                    for x in (Int(rect.minX) + 2)..<(Int(rect.maxX) - 2) {
                        // The rounded corners mix the border, header and paper.
                        if (x < 8 || x >= bitmap.width - 8) && (y < 8 || y >= bitmap.height - 8) { continue }
                        if similar(x, y, background) { continue }
                        if padded.contains(CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)) { inside += 1 }
                        else { outside += 1 }
                    }
                }
                #expect(outside == 0, "ink outside the padding for cell \(row),\(column)")
                if !geometry.lines[row * geometry.columns + column].isEmpty {
                    #expect(inside > 0, "no ink in cell \(row),\(column)")
                }
            }
        }
    }
}

@MainActor func tableViews(in view: NSView) -> [TableView] {
    if let table = view as? TableView { return [table] }
    return view.subviews.flatMap { tableViews(in: $0) }
}

@MainActor private func onlyTable(in view: NSView) -> TableView? {
    let tables = tableViews(in: view)
    #expect(tables.count == 1)
    return tables.first
}

@MainActor final class TableTestMount {
    let window: NSWindow
    let view = NSHostingView(rootView: AnyView(EmptyView()))

    init(width: CGFloat, height: CGFloat) {
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        window = offscreenWindow(contentRect: frame, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        view.sizingOptions = []
        window.contentView = view
        view.frame = frame
    }

    func show<V: View>(_ content: V, scheme: ColorScheme = .light) {
        view.rootView = AnyView(content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.surface0).environment(\.colorScheme, scheme))
    }

    func layout(passes: Int = 8) async {
        for _ in 0..<passes {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func png() throws -> Data {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    func close() { window.close() }
}

private func footprintMB() -> Double {
    var info = rusage_info_v2()
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0) }
    }
    return result == 0 ? Double(info.ri_phys_footprint) / 1_048_576 : 0
}
