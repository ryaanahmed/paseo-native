#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// What the nav keys draw and scroll, mounted offscreen: the timeline's key scrolls in a real scroller, the pane
/// accent and the row outline rendered to an image, and the two followers in the inbox tests' window, which is
/// never put on screen.
@MainActor @Suite(.serialized) struct NavKeysDrawingTests {
    // MARK: Key scrolls in the timeline

    @Test func keyScrollsStayInsideTheContentAndFollowOnlyAtTheBottom() async throws {
        let fixture = KeyScrollFixture()
        let (window, view) = await InboxKeyboardTests.show(KeyScrollFixtureView(fixture: fixture))
        defer { window.contentView = nil }
        #expect(await InboxKeyboardTests.until { fixture.viewport.height > 0 })
        let viewport = fixture.viewport.height
        let last = KeyScrollFixture.contentHeight - viewport
        #expect(last > 1000)
        func offset() -> CGFloat { fixture.viewport.offset }
        func scroll(_ move: TimelineKeyScrolls.Move) async {
            fixture.keyScrolls.request(move)
            view.layoutSubtreeIfNeeded()
            await InboxKeyboardTests.settle()
        }

        // At the top a move up stays at the top.
        #expect(offset() < 1)
        await scroll(.points(-60))
        #expect(offset() < 1)
        #expect(!fixture.following)

        // A line, then half a page, from where the list is.
        await scroll(.points(60))
        #expect(abs(offset() - 60) < 2, "\(offset())")
        await scroll(.pages(0.5))
        #expect(abs(offset() - (60 + viewport / 2)) < 2, "\(offset())")
        #expect(!fixture.following)

        // A move past the end stops at the bottom and follows again.
        await scroll(.points(100_000))
        #expect(abs(offset() - last) < 2, "\(offset()) of \(last)")
        #expect(fixture.following)
        await scroll(.pages(1))
        #expect(abs(offset() - last) < 2, "\(offset()) of \(last)")
        #expect(fixture.following)

        // A move up from the bottom leaves it, so following stops.
        await scroll(.pages(-1))
        #expect(abs(offset() - (last - viewport)) < 2, "\(offset())")
        #expect(!fixture.following)

        // The top, from anywhere.
        await scroll(.top)
        #expect(offset() < 1, "\(offset())")
        #expect(!fixture.following)
    }

    // MARK: The marks

    @Test func thePaneAccentAndTheRowOutlineDrawOnlyWhereTheKeysAre() throws {
        let model = AppModel(testHosts: [])
        let rows = ["row:a", "row:b", "row:c"]
        let ref = AgentRef(serverId: "s", agentId: "b")
        model.keyboard.sidebarRow = NavSidebarRow(id: "row:b", ref: ref, groupId: "g", indexInGroup: 1, isChild: false)
        let marks = VStack(spacing: 0) {
            ForEach(rows, id: \.self) { id in
                Color.white.frame(width: 200, height: MarkFixture.rowHeight).navRow(.sidebar, id: id)
            }
        }
        .overlay(alignment: .top) { NavPaneEdge(pane: .sidebar) }
        .background(Color.white)
        .environment(model)

        // The keys in the sidebar: its accent along the top, the outline on b alone.
        model.keyboard.pane = .sidebar
        let drawn = try MarkFixture.render(marks)
        #expect(drawn.inked(fromY: 0, toY: 2) > 100, "accent")
        #expect(drawn.inked(fromY: 4, toY: 36) == 0, "row a")
        #expect(drawn.inked(fromY: 40, toY: 80) > 100, "row b")
        #expect(drawn.inked(fromY: 84, toY: 120) == 0, "row c")

        // The keys in the main pane: the sidebar draws neither.
        model.keyboard.pane = .main
        let quiet = try MarkFixture.render(marks)
        #expect(quiet.inked(fromY: 0, toY: 120) == 0)
    }

    // MARK: The followers

    @Test func theListFollowerScrollsTheHighlightedRowIntoView() async throws {
        let model = AppModel(testHosts: [])
        let plugin = FakeInboxPlugin(["list": InboxModelTests.listJSON([])])
        await model.inbox.refresh(target: "winbox", client: InboxClient(transport: plugin))
        model.destination = .inbox
        model.keyboard.pane = .main
        #expect(model.navMainPage == .inbox)
        let (window, view) = await InboxKeyboardTests.show(FollowerFixtureView(list: .inbox, fixture: FollowerFixture()).environment(model))
        defer { window.contentView = nil }
        let scroll = try #require(InboxKeyboardTests.find(NSScrollView.self, in: view))
        #expect(scroll.contentView.bounds.origin.y < 1)

        model.keyboard.inboxRow = "150"
        #expect(await InboxKeyboardTests.until { Self.shows(row: 150, in: scroll) }, "\(scroll.contentView.bounds)")
        model.keyboard.inboxRow = "2"
        #expect(await InboxKeyboardTests.until { Self.shows(row: 2, in: scroll) }, "\(scroll.contentView.bounds)")
    }

    @Test func theSidebarFollowerShowsTheWholeGroupThenScrollsToTheRow() async throws {
        let model = AppModel(testHosts: [])
        model.keyboard.pane = .sidebar
        let fixture = FollowerFixture()
        let (window, view) = await InboxKeyboardTests.show(FollowerFixtureView(list: .sidebar, fixture: fixture).environment(model))
        defer { window.contentView = nil }
        let scroll = try #require(InboxKeyboardTests.find(NSScrollView.self, in: view))

        // A row past the group's first eight: the group opens, then the row comes into view.
        let ref = AgentRef(serverId: "s", agentId: "150")
        model.keyboard.sidebarRow = NavSidebarRow(id: "row:150", ref: ref, groupId: "g", indexInGroup: 150, isChild: false)
        #expect(await InboxKeyboardTests.until { fixture.expandedAll.contains("g") })
        #expect(await InboxKeyboardTests.until { Self.shows(row: 150, in: scroll) }, "\(scroll.contentView.bounds)")

        // With the keys in the main pane the sidebar's highlight moves nothing.
        model.keyboard.pane = .main
        model.keyboard.sidebarRow = NavSidebarRow(id: "row:3", ref: ref, groupId: "g", indexInGroup: 3, isChild: false)
        await InboxKeyboardTests.settle()
        #expect(Self.shows(row: 150, in: scroll))
    }

    /// Whether the row's whole height is inside the scroll view's visible rectangle.
    static func shows(row: Int, in scroll: NSScrollView) -> Bool {
        let visible = scroll.contentView.bounds
        let top = CGFloat(row) * FollowerFixture.rowHeight
        return top >= visible.minY - 1 && top + FollowerFixture.rowHeight <= visible.maxY + 1
    }
}

// MARK: Fixtures

/// The session view's scroll state, held where the test can read it.
@Observable @MainActor private final class KeyScrollFixture {
    static let contentHeight: CGFloat = 6000
    var following = false
    var restoreOffset: CGFloat?
    var pendingAnchor: TimelineReadingAnchor?
    var pendingJump: String?
    let keyScrolls = TimelineKeyScrolls()
    let viewport = TimelineViewport()
}

/// The session timeline's scroller over fixed-height content, with the session view's geometry recording.
private struct KeyScrollFixtureView: View {
    @Bindable var fixture: KeyScrollFixture

    var body: some View {
        let requests = TimelineScrollRequests(
            following: $fixture.following, followEnabled: true, bottomJumps: 0, revision: 1,
            restoreOffset: $fixture.restoreOffset, loaded: true, pendingAnchor: $fixture.pendingAnchor,
            pendingJump: $fixture.pendingJump, keyScrolls: fixture.keyScrolls)
        TimelineScroller(initialPosition: ScrollPosition(edge: .top), requests: requests, viewport: fixture.viewport) {
            VStack(spacing: 0) {
                Color.clear.frame(height: KeyScrollFixture.contentHeight - 2)
                Color.clear.frame(height: 2).id(TimelineScroller<EmptyView>.bottomID)
            }
            .frame(maxWidth: .infinity)
        }
        .onScrollGeometryChange(for: TimelineFollowGeometry.self) { TimelineFollowGeometry($0) } action: { _, geometry in
            fixture.viewport.offset = geometry.offset
            fixture.viewport.height = geometry.viewport
            fixture.viewport.contentHeight = geometry.height
        }
    }
}

/// An image of the marks and a count of its coloured pixels in a band of points.
private struct MarkFixture {
    static let rowHeight: CGFloat = 40
    static let scale: CGFloat = 2
    let bitmap: NSBitmapImageRep

    @MainActor static func render(_ view: some View) throws -> MarkFixture {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        let image = try #require(renderer.cgImage)
        return MarkFixture(bitmap: NSBitmapImageRep(cgImage: image))
    }

    /// Pixels that are not white between two heights, in points from the top.
    func inked(fromY top: CGFloat, toY bottom: CGFloat) -> Int {
        var count = 0
        let rows = Int(top * Self.scale)..<min(Int(bottom * Self.scale), bitmap.pixelsHigh)
        for y in rows {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if color.redComponent < 0.8 || color.greenComponent < 0.8 || color.blueComponent < 0.8 { count += 1 }
            }
        }
        return count
    }
}

/// The sidebar's groups showing all their rows.
@Observable @MainActor private final class FollowerFixture {
    static let rowHeight: CGFloat = 40
    var expandedAll: Set<String> = []
}

/// Two hundred rows in a scroll view with the follower its list uses.
private struct FollowerFixtureView: View {
    let list: NavList
    @Bindable var fixture: FollowerFixture

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(0..<200, id: \.self) { index in
                        Text("\(index)")
                            .frame(maxWidth: .infinity, minHeight: FollowerFixture.rowHeight, maxHeight: FollowerFixture.rowHeight)
                            .navRow(list, id: list == .sidebar ? "row:\(index)" : "\(index)")
                    }
                }
            }
            .background {
                if list == .sidebar {
                    NavSidebarFollower(proxy: proxy, expandedAll: $fixture.expandedAll, rowsPerGroup: 8)
                } else {
                    NavListFollower(list: list, proxy: proxy)
                }
            }
        }
    }
}
#endif
