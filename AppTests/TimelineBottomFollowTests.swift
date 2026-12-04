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

    /// Measured at a return to latest: SwiftUI's offset ran 72 points ahead of AppKit's clip view,
    /// so SwiftUI read the bottom while new output sat below the fold.
    @Test func followCheckPrefersAppKitsDistance() {
        // Without AppKit's distance (iOS): SwiftUI's.
        #expect(TimelineFollowCheck.decide(reported: 0, appKit: nil) == .held)
        #expect(TimelineFollowCheck.decide(reported: 200, appKit: nil) == .scroll)
        // Both agree.
        #expect(TimelineFollowCheck.decide(reported: 1, appKit: 1) == .held)
        #expect(TimelineFollowCheck.decide(reported: 357, appKit: 357) == .scroll)
        // SwiftUI reads the bottom, AppKit is 72 short: AppKit's clip view moves.
        #expect(TimelineFollowCheck.decide(reported: 0, appKit: 72) == .clip)
        // The clip view is past the end of a document that shrank under it.
        #expect(TimelineFollowCheck.decide(reported: 0, appKit: -470) == .clip)
        #expect(TimelineFollowCheck.decide(reported: 900, appKit: -470) == .scroll)
        // AppKit at the bottom wins over SwiftUI's stale geometry.
        #expect(TimelineFollowCheck.decide(reported: 300, appKit: 0) == .held)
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

    /// The session timeline's shape: lazy rows of uneven height, a bottom marker, the follow modifier, a measured
    /// minimum height and a composer inset that grows as he types. Before the follow modifier stopped scrolling
    /// from its geometry callback, the first layout of this view never finished: the scroll to the marker made
    /// rows measure, the content height changed, the callback scrolled again, and the test process sat at full
    /// CPU in one update pass, as his client did on 4 December.
    @Test func lazyTimelineSettlesWhileFollowing() async throws {
        let model = LazyFollowFixture()
        let (window, view) = lazyFollowWindow(model)
        defer { window.close() }
        await settleLazy(view)
        #expect(model.geometry?.nearBottom == true, "\(String(describing: model.geometry))")
        #expect(model.following)

        // The composer grows and shrinks a line at a time, as typing does.
        for step in 1...8 {
            model.geometryCalls = 0
            model.inset = 60 + CGFloat(step % 5) * 17.5
            await settleLazy(view)
            #expect(model.geometryCalls < 40, "inset \(model.inset): \(model.geometryCalls) geometry callbacks")
            #expect(model.geometry?.nearBottom == true, "\(String(describing: model.geometry))")
        }

        // A seat's reply arrives while following.
        for _ in 0..<4 {
            model.geometryCalls = 0
            model.rows.append(model.rows.count)
            await settleLazy(view)
            #expect(model.geometryCalls < 40, "rows \(model.rows.count): \(model.geometryCalls) geometry callbacks")
            #expect(model.geometry?.nearBottom == true, "\(String(describing: model.geometry))")
        }
        #expect(model.following)
    }

    /// "Scroll to bottom" and a send stop reading, follow again and scroll to the bottom marker once, as
    /// `AgentView.returnToLatest` does; over the lazy timeline that settles at the bottom.
    @Test func scrollToTheBottomMarkerSettles() async throws {
        let model = LazyFollowFixture()
        let (window, view) = lazyFollowWindow(model)
        defer { window.close() }
        await settleLazy(view)
        model.following = false
        model.position.scrollTo(y: 0)
        await settleLazy(view)
        #expect(model.geometry?.nearBottom == false)

        model.geometryCalls = 0
        model.following = true
        model.position.scrollTo(id: LazyFollowFixture.bottomID, anchor: .bottom)
        await settleLazy(view)
        #expect(model.geometryCalls < 40, "\(model.geometryCalls) geometry callbacks")
        #expect(model.geometry?.nearBottom == true, "\(String(describing: model.geometry))")
    }
}

@MainActor private func lazyFollowWindow(_ model: LazyFollowFixture) -> (NSWindow, NSHostingView<LazyFollowFixtureView>) {
    let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.borderless])
    window.isReleasedWhenClosed = false
    let view = NSHostingView(rootView: LazyFollowFixtureView(model: model))
    view.sizingOptions = []
    window.contentView = view
    view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
    return (window, view)
}

/// Lays the view out for a fixed number of turns; a pass that never ends hangs here.
@MainActor private func settleLazy(_ view: NSView) async {
    for _ in 0..<30 {
        view.layoutSubtreeIfNeeded()
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(10))
    }
}

@Observable @MainActor private final class LazyFollowFixture {
    static let bottomID = "bottom"
    var rows: [Int] = Array(0..<300)
    var inset: CGFloat = 60
    var following = true
    var position = ScrollPosition(idType: String.self, edge: .bottom)
    var viewportHeight: CGFloat = 0
    var geometry: TimelineFollowGeometry?
    @ObservationIgnored var geometryCalls = 0
}

/// The parts of `AgentView`'s timeline that take part in its scrolling.
private struct LazyFollowFixtureView: View {
    @Bindable var model: LazyFollowFixture
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                Color.clear.frame(height: 2)
                ForEach(model.rows, id: \.self) { i in
                    Text(String(repeating: "word \(i) ", count: (i * 37) % 120 + 1))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 700, alignment: .leading)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity)
                }
                Color.clear.frame(height: 2).id(LazyFollowFixture.bottomID)
            }
            .frame(minHeight: model.viewportHeight, alignment: .bottom)
            .scrollTargetLayout()
        }
        .scrollPosition($model.position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .alignment)
        .modifier(TimelineBottomFollow(following: $model.following, position: $model.position,
                                       enabled: true, bottomID: LazyFollowFixture.bottomID))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.viewportHeight = $0 }
        .onScrollGeometryChange(for: TimelineFollowGeometry.self) { TimelineFollowGeometry($0) } action: { _, value in
            model.geometryCalls += 1
            model.geometry = value
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Color.gray.frame(height: model.inset)
        }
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
