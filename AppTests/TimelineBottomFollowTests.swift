import AppKit
import SwiftUI
import Testing
@testable import PaseoUI

@Suite(.serialized) @MainActor struct TimelineBottomFollowTests {
    @Test func contentGrowthDoesNotCancelFollowButUserReadingDoes() {
        let bottom = TimelineFollowGeometry(offset: 600, height: 1000, viewport: 400)
        let grown = TimelineFollowGeometry(offset: 600, height: 1600, viewport: 400)
        // Growth during a scroll that reached the bottom and did not move up keeps following.
        #expect(!grown.nearBottom)
        #expect(grown.followingAfterUserScroll(bottomOffset: 600))
        #expect(!grown.followingAfterUserScroll(bottomOffset: nil))
        // Moving up after reaching the bottom ends it.
        let up = TimelineFollowGeometry(offset: 400, height: 1600, viewport: 400)
        #expect(!up.followingAfterUserScroll(bottomOffset: 600))
        let returned = TimelineFollowGeometry(offset: 1200, height: 1600, viewport: 400)
        #expect(returned.followingAfterUserScroll(bottomOffset: nil))
        let partWay = TimelineFollowGeometry(offset: 800, height: 1600, viewport: 400)
        #expect(!partWay.followingAfterUserScroll(bottomOffset: nil))
        // Wheeled down to the bottom while output arrived: the rest is short, the scroll reached it.
        let shortOfGrowth = TimelineFollowGeometry(offset: 1200, height: 1760, viewport: 400)
        #expect(shortOfGrowth.followingAfterUserScroll(bottomOffset: 1200))
        // Measured in the session view with its composer: at the bottom the offset plus the container
        // reaches the content height; the composer's 144-point inset is not part of the distance.
        let session = TimelineFollowGeometry(offset: 2_663_742.5, height: 2_664_299, viewport: 556)
        #expect(abs(session.distanceFromBottom - 0.5) < 0.01 && session.nearBottom)
    }

    @Test func onlyScrollsThePersonMakesChangeFollow() {
        #expect(TimelineUserScroll(from: .idle, to: .interacting) == .began)
        #expect(TimelineUserScroll(from: .idle, to: .tracking) == .began)
        #expect(TimelineUserScroll(from: .animating, to: .interacting) == .began)
        #expect(TimelineUserScroll(from: .tracking, to: .interacting) == .neither)
        #expect(TimelineUserScroll(from: .interacting, to: .decelerating) == .neither)
        #expect(TimelineUserScroll(from: .decelerating, to: .idle) == .ended)
        #expect(TimelineUserScroll(from: .interacting, to: .idle) == .ended)
        #expect(TimelineUserScroll(from: .decelerating, to: .animating) == .ended)
        // A programmatic scroll is not the person's.
        #expect(TimelineUserScroll(from: .idle, to: .animating) == .neither)
        #expect(TimelineUserScroll(from: .animating, to: .idle) == .neither)
    }

    @Test func nativeScrollViewFollowsRepeatedLargeGrowth() async throws {
        let model = FollowFixture()
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: FollowFixtureView(model: model))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        func settle(_ predicate: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            repeat {
                view.layoutSubtreeIfNeeded()
                await Task.yield()
                if predicate() { return true }
            } while ContinuousClock.now < deadline
            return false
        }
        #expect(await settle { model.geometry?.nearBottom == true })
        for height: CGFloat in [1800, 2900, 4700] {
            model.height = height
            #expect(await settle { model.geometry?.height == height && model.geometry?.nearBottom == true })
            #expect(model.following)
        }
        func findScroll(_ node: NSView) -> NSScrollView? {
            if let scroll = node as? NSScrollView { return scroll }
            return node.subviews.lazy.compactMap { findScroll($0) }.first
        }
        let scroll = try #require(findScroll(view))
        func wheel(_ delta: Int32) throws {
            let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                          wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0))
            let event = try #require(NSEvent(cgEvent: cg))
            scroll.scrollWheel(with: event)
        }
        try wheel(250)
        #expect(await settle { !model.following && model.geometry?.nearBottom == false })
        let readingOffset = try #require(model.geometry?.offset)
        model.height = 5200
        #expect(await settle { model.geometry?.height == 5200 })
        #expect(!model.following)
        #expect(abs((model.geometry?.offset ?? -1000) - readingOffset) < 2)
        try wheel(-10000)
        #expect(await settle { model.following && model.geometry?.nearBottom == true })
        model.height = 5500
        #expect(await settle { model.geometry?.height == 5500 && model.geometry?.nearBottom == true })
        // 与搜索/历史定位相同：显式退出跟随后，继续流式增高不把位置拉回。
        model.following = false
        model.position.scrollTo(y: 300)
        #expect(await settle { abs((model.geometry?.offset ?? -1000) - 300) < 2 })
        model.height = 5800
        #expect(await settle { model.geometry?.height == 5800 })
        #expect(!model.following)
        #expect(abs((model.geometry?.offset ?? -1000) - 300) < 2)
        model.following = true
        model.position.scrollTo(edge: .bottom)
        #expect(await settle { model.geometry?.nearBottom == true })
        model.height = 7000
        #expect(await settle { model.geometry?.height == 7000 && model.geometry?.nearBottom == true })
        model.selectingText = true
        #expect(await settle { !model.following })
        let selectedOffset = try #require(model.geometry?.offset)
        model.height = 7600
        #expect(await settle { model.geometry?.height == 7600 })
        #expect(abs((model.geometry?.offset ?? -1000) - selectedOffset) < 2)
        model.selectingText = false
        model.height = 8000
        #expect(await settle { model.geometry?.height == 8000 })
        #expect(!model.following)
        #expect(abs((model.geometry?.offset ?? -1000) - selectedOffset) < 2)
    }
}

@Observable @MainActor private final class FollowFixture {
    var height: CGFloat = 1000
    var following = true
    var selectingText = false
    var position = ScrollPosition(edge: .bottom)
    var geometry: TimelineFollowGeometry?
}

private struct FollowFixtureView: View {
    @Bindable var model: FollowFixture
    var body: some View {
        ScrollView {
            Color.clear.frame(height: model.height)
                .preference(key: ReplySelectionPreference.self, value: model.selectingText)
        }
        .scrollPosition($model.position)
        .defaultScrollAnchor(.bottom)
        .modifier(TimelineBottomFollow(following: $model.following, position: $model.position, enabled: true))
        .onScrollGeometryChange(for: TimelineFollowGeometry.self) { TimelineFollowGeometry($0) } action: { _, value in
            model.geometry = value
        }
    }
}
