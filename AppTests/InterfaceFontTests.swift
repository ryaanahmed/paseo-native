import AppKit
import CoreText
import Testing
@testable import PaseoUI

@Suite @MainActor struct InterfaceFontTests {
    /// The interface uses one fixed-width face: Zed's buffer font when installed, else the system monospaced font.
    @Test func interfaceFontIsFixedWidth() {
        let font = AppFont.platform(size: Theme.base)
        #expect(font.isFixedPitch)
        if AppFont.zedFontInstalled { #expect(font.familyName == AppFont.zedBufferFamily) }
        #expect(AppFont.platform(size: Theme.base, weight: .semibold).isFixedPitch)
    }

    /// Chinese titles fall back to a face that has the glyphs, and a mixed line keeps a readable height
    /// within the sidebar's 34-point row.
    @Test func chineseTextFallsBackAndFitsTheRow() throws {
        let font = AppFont.platform(size: Theme.base + 1)
        let text = "修复侧栏会话 sidebar 标题"
        let chinese = "修复侧栏会话" as NSString
        let fallback = CTFontCreateForString(font as CTFont, chinese as CFString, CFRange(location: 0, length: chinese.length))
        var characters = [UniChar](repeating: 0, count: chinese.length)
        chinese.getCharacters(&characters, range: NSRange(location: 0, length: chinese.length))
        var glyphs = [CGGlyph](repeating: 0, count: chinese.length)
        #expect(CTFontGetGlyphsForCharacters(fallback, characters, &glyphs, chinese.length))

        let storage = NSTextStorage(string: text, attributes: [.font: font])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 1000, height: 1000))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let height = layout.usedRect(for: container).height
        #expect(height >= font.pointSize)
        #expect(height <= 34)
    }
}
