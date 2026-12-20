import AppKit
import SwiftUI
import Testing
@testable import PaseoUI

/// A fixed-height stand-in for each row and for the composer isolates lazy placement from text measurement.
/// The scroller, follow policy, scroll targets and composer size counter are the session's own.
@Suite(.serialized) @MainActor struct TimelinePlacementTests {
    @Test func visibleRowsAndLandingShareTheReservedPositions() {
        let extent = TimelineExtent([PlacementRow(id: "a", height: 709), PlacementRow(id: "b", height: 1560),
                                     PlacementRow(id: "c", height: 25)], height: \.height)
        #expect(extent.height == 2322)
        #expect(extent.visible(in: 709..<723).isEmpty)
        #expect(extent.visible(in: 708..<724).map(\.id) == ["a", "b"])
        #expect(extent.visible(in: 2322..<3000).isEmpty)

        let viewport = TimelineViewport()
        viewport.extent = extent
        viewport.columnTop = 16
        viewport.height = 500
        viewport.offset = 800
        #expect(viewport.windowAnchor == TimelineReadingAnchor(id: "b", top: -61))
        var landing = TimelineLanding(top: 16)
        let target = extent.row("b").map { viewport.columnTop + $0.top }
        let first = landing.step(.init(offset: 0, contentHeight: 2354, viewport: 500, minY: nil, reservedTop: target))
        #expect(first.action == .scroll(723))
    }

    @Test func wheelSettlesWithFiveFixedRows() async throws {
        let model = PlacementTimeline()
        let frame = NSRect(x: 0, y: 0, width: 904, height: 885)
        let window = offscreenWindow(contentRect: frame, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let column = PlacementColumn(model: model)
        let view = NSHostingView(rootView: PlacementPane(content: AnyView(PlacementPane(content: AnyView(column)))))
        window.contentView = view
        view.frame = frame
        let watchdog = MainThreadWatchdog(limit: .seconds(1))
        defer { watchdog.stop() }

        // Count the synchronous layout and the graph flush it queues before the main actor resumes.
        var peak = 0
        func step(_ name: String, _ action: () -> Void = {}) async {
            watchdog.enter(name)
            model.estimates.removeAll(keepingCapacity: true)
            ComposerSizeCounters.requests = 0
            ComposerSizeCounters.misses = 0
            action()
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(1))
            let count = ComposerSizeCounters.requests
            if count > peak {
                peak = count
                print("PLACEMENT \(name) requests=\(count) misses=\(ComposerSizeCounters.misses)"
                      + " estimates=\(model.estimates)")
            }
        }

        await step("mount")
        let scroll = try #require(InboxConversationTests.scrollViews(in: view).first)

        // The five rows, the two end markers and the six gaps total 5,414 points. After the
        // initial jump the height must stay fixed as rows enter and leave the viewport.
        await step("load") {
            model.rows = [
                PlacementRow(id: "prompt", height: 709),
                PlacementRow(id: "reply", height: 1560),
                PlacementRow(id: "summary", height: 25),
                PlacementRow(id: "tall-reply", height: 3000),
                PlacementRow(id: "footer", height: 32),
            ]
            model.jumps += 1
        }
        for _ in 0..<30 { await step("settle") }
        try #require(TimelineFollowCounters.geometry.viewport == 709)
        try #require(TimelineFollowCounters.geometry.height == 5414)
        try #require(model.viewport.extent?.height == 5382)
        model.checking = true
        peak = 0

        // Scroll away and back across the tall reply with both trackpad phases and plain wheel steps.
        let distances: [Int32] = [730, 1000, 1370, 1800, 2600, 4000, 500]
        for turn in 0..<(10 * distances.count) {
            let amount = distances[turn % distances.count]
            for i in 0..<24 {
                let points = amount * (i < 11 ? 1 : -1)
                let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                                 wheel1: points, wheel2: 0, wheel3: 0))
                if turn % 2 == 0 {
                    event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    event.setIntegerValueField(.scrollWheelEventScrollPhase, value: i == 0 ? 1 : i == 23 ? 4 : 2)
                }
                let wheel = try #require(NSEvent(cgEvent: event))
                await step("turn \(turn) wheel \(i)") { scroll.scrollWheel(with: wheel) }
            }
            for _ in 0..<3 { await step("quiet") }
        }

        // An ordinary row transition asked for 135 sizes. Allow several transitions in one step.
        print("PLACEMENT wheel peak=\(peak)")
        #expect(peak <= 1024)
        #expect(model.unexpectedHeight == nil)
        #expect(model.seen == Set(model.rows.map(\.id)))
        watchdog.expectNoStall()
    }
}

private struct PlacementRow: Identifiable {
    let id: String
    let height: CGFloat
}

@Observable @MainActor private final class PlacementTimeline {
    var rows: [PlacementRow] = []
    var jumps = 0
    var following = true
    @ObservationIgnored var estimates: [CGFloat] = []
    @ObservationIgnored var checking = false
    @ObservationIgnored var seen: Set<String> = []
    @ObservationIgnored var unexpectedHeight: CGFloat?
    let viewport = TimelineViewport()
}

private struct PlacementColumn: View {
    @Bindable var model: PlacementTimeline

    var body: some View {
        let requests = TimelineScrollRequests(following: $model.following, followEnabled: true, bottomJumps: model.jumps,
                                              revision: model.rows.count, pendingHold: .constant(nil))
        VStack(spacing: 0) {
            TimelineScroller(initialPosition: ScrollPosition(idType: String.self, edge: .bottom), requests: requests,
                             viewport: model.viewport, mountedRange: model.rows.indices) {
                VStack(alignment: .leading, spacing: TimelineExtent.spacing) {
                    Color.clear.frame(height: 2)
                    TimelineColumn(extent: TimelineExtent(model.rows, height: \.height), viewportHeight: 709, viewport: model.viewport) { item in
                        Color.gray.frame(height: item.height).modifier(ReadingColumn())
                            .onAppear { model.seen.insert(item.id) }
                    }
                    Color.clear.frame(height: 2).id(TimelineScroller<EmptyView>.bottomID)
                }
                .frame(minHeight: 709, alignment: .bottom)
                .scrollTargetLayout()
                .coordinateSpace(.named(LightboxGallery.coordinateSpace))
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                // Sample before duplicate values are coalesced. No view observes this test counter.
                let height = geometry.contentSize.height
                MainActor.assumeIsolated {
                    if model.checking && height != 5414 { model.unexpectedHeight = height }
                    if model.estimates.count < 32 { model.estimates.append(height) }
                }
                return height
            } action: { _, _ in }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.blue.frame(height: 144).composerSizeBoundary()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The flexible stacks around the session ask for several sizes whenever placement invalidates layout.
private struct PlacementPane: View {
    let content: AnyView

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                Color.clear.frame(height: 16)
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: 380)
            Color.clear.frame(width: 4)
        }
    }
}
