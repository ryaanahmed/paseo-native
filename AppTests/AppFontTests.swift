import AppKit
import Testing
@testable import PaseoUI

@Suite @MainActor struct AppFontTests {
    /// A size and weight is looked up once and kept.
    @Test func fontsAreLookedUpOncePerSizeAndWeight() {
        #expect(!AppFont.holdsFont(size: 13.25, weight: .medium))
        let font = AppFont.platform(size: 13.25, weight: .medium)
        #expect(AppFont.holdsFont(size: 13.25, weight: .medium))
        #expect(!AppFont.holdsFont(size: 13.25, weight: .bold))
        #expect(AppFont.platform(size: 13.25, weight: .medium) === font)
        #expect(font.pointSize == 13.25)
    }
}
