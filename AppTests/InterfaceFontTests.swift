import AppKit
import CoreText
import SwiftUI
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

    /// A weight heavier than any installed face renders in the regular face: no synthesised bold.
    @Test func weightWithoutAFaceRendersRegular() {
        guard AppFont.zedFontInstalled, !AppFont.hasFace(weight: NSFont.Weight.semibold.rawValue) else { return }
        #expect(AppFont.platform(size: 14, weight: .semibold).fontName == AppFont.platform(size: 14).fontName)
        #expect(Self.ink(Text(Self.sample).font(.ui(size: 14, weight: .semibold))) == Self.ink(Text(Self.sample).font(.ui(size: 14))))
    }

    /// The app registers font smoothing off, as the stock client and Zed draw. Core Text reads the preference
    /// once, at the first text drawn in a process, so this checks the registered value; the ink a fresh process
    /// draws with it was measured separately (about 15% less than with smoothing).
    @Test func fontSmoothingIsRegisteredOff() {
        AppFont.registerRenderingDefaults()
        #expect(UserDefaults.standard.object(forKey: "AppleFontSmoothing") as? Int == 0)
        let font = AppFont.platform(size: 14)
        #expect(Self.ink(lineOf: font, smoothing: true) > Self.ink(lineOf: font, smoothing: false))
    }

    static let sample = "The quick brown fox jumps over 13 lazy dogs"

    /// Total darkness of a view rendered black on white at 2x, offscreen.
    static func ink(_ view: some View) -> Double {
        let renderer = ImageRenderer(content: view.foregroundStyle(.black).padding(4).background(Color.white))
        renderer.scale = 2
        guard let image = renderer.cgImage else { return -1 }
        let context = bitmap(width: image.width, height: image.height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return darkness(context)
    }

    /// Total darkness of the sample drawn with Core Text, with font smoothing forced on or off.
    static func ink(lineOf font: NSFont, smoothing: Bool) -> Double {
        let text = NSAttributedString(string: sample, attributes: [.font: font, .foregroundColor: NSColor.black])
        let size = text.size()
        let context = bitmap(width: Int(size.width * 2) + 8, height: Int(size.height * 2) + 8)
        context.scaleBy(x: 2, y: 2)
        context.setAllowsFontSmoothing(smoothing)
        context.setShouldSmoothFonts(smoothing)
        context.textPosition = CGPoint(x: 2, y: 4)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        return darkness(context)
    }

    static func bitmap(width: Int, height: Int) -> CGContext {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }

    static func darkness(_ context: CGContext) -> Double {
        let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
        var sum = 0.0
        for i in stride(from: 0, to: context.width * context.height * 4, by: 4) { sum += Double(255 - Int(pixels[i])) / 255 }
        return sum
    }
}
