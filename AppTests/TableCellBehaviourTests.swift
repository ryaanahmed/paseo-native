import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

// A table cell with no web link is plain selectable text; a cell with one keeps the link's hover preview, keyboard
// access, context menu and VoiceOver actions. This test mounts the same tables with every cell built the full way
// (`MarkdownView.fullTableCells`, as before) and the light way, and compares the pixels. SwiftUI builds no
// accessibility tree and answers no context menu offscreen, so VoiceOver and the right click are checked by hand.

/// Plain cells, file and command links, and two cells with a web link.
private let behaviourTable = """
    | Name | Notes | Link |
    | --- | --- | --- |
    | item 1 | 读取器为每个文件保留一个游标 | See [the guide](https://example.com/guide) |
    | `Sources/App.swift:12` | **done** ✅ | `/compact` |
    | plain | *pending* | https://example.com/a/b and [docs](https://example.com/docs) |
    """

@MainActor private final class Mounted {
    let window: NSWindow
    let view: NSHostingView<AnyView>

    init(text: String, width: CGFloat, height: CGFloat = 1600) {
        window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        view = NSHostingView(rootView: AnyView(MarkdownView(text: text)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .environment(\.colorScheme, .light).background(Color.white)))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
    }

    func settle() async {
        for _ in 0..<8 {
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

@Suite(.serialized) @MainActor struct TableCellBehaviourTests {
    /// Light cells draw pixel for pixel as full cells: underlined file and command links, emoji, Chinese, bold,
    /// italic, code, and the web-link cells beside them, at two widths.
    @Test(arguments: [CGFloat(760), 480]) func lightCellsDrawTheSame(width: CGFloat) async throws {
        MarkdownView.useTableGrid = true
        defer { MarkdownView.useTableGrid = false }
        for (name, text) in [("links", behaviourTable), ("fixture", tableFrameFixture())] {
            defer { MarkdownView.fullTableCells = false }
            MarkdownView.fullTableCells = true
            let fullMount = Mounted(text: text, width: width)
            defer { fullMount.close() }
            await fullMount.settle()
            let full = try fullMount.png()
            MarkdownView.fullTableCells = false
            let lightMount = Mounted(text: text, width: width)
            defer { lightMount.close() }
            await lightMount.settle()
            let light = try lightMount.png()

            // A Bool, so a failure does not diff two images byte by byte.
            let same = full == light
            if !same {
                let directory = FileManager.default.temporaryDirectory
                try full.write(to: directory.appendingPathComponent("paseo-tablecell-\(name)-\(Int(width))-full.png"))
                try light.write(to: directory.appendingPathComponent("paseo-tablecell-\(name)-\(Int(width))-light.png"))
            }
            #expect(same, "\(name) at \(width): light cells drew differently; images in \(FileManager.default.temporaryDirectory.path)")
        }
    }
}
