import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The main window's title bar and pane edges, read from a real window that never shows.
@MainActor @Suite(.serialized) struct WindowChromeTests {
    static let workspaceDirectory = "/test/project"

    /// One host with a git workspace holding one session, a changed file in it, and the Inbox shown.
    static func model() async -> (AppModel, HostStore) {
        let host = HostStore(offer: .direct(serverId: "chrome-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "test", clientId: "test", appVersion: "test")
        host.workspaces["w"] = Workspace(["id": "w", "projectId": "p", "projectDisplayName": "project", "projectKind": "git",
                                          "projectRootPath": .string(workspaceDirectory),
                                          "workspaceDirectory": .string(workspaceDirectory)])!
        host.agents["a"] = Agent(["id": "a", "workspaceId": "w", "cwd": .string(workspaceDirectory), "title": "Fix the title bar",
                                  "status": "idle", "createdAt": "2026-12-04T09:00:00Z"])!
        host.diffs[workspaceDirectory] = CheckoutDiff(["files": [
            ["path": "App/Sources/RootView.swift", "additions": 12, "deletions": 3],
            ["path": "App/Sources/UI/Theme.swift", "additions": 4, "deletions": 0],
        ]])
        let model = AppModel(testHosts: [host])
        model.hostFilter = nil
        let plugin = FakeInboxPlugin(["list": InboxModelTests.listJSON([("w-1", "waiting_on_seat")])])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        return (model, host)
    }

    enum Page: String, CaseIterable { case session, inbox, seats, start }

    static func show(_ page: Page, in model: AppModel) {
        switch page {
        case .session: model.open(AgentRef(serverId: "chrome-test", agentId: "a"))
        case .inbox: model.openInbox()
        case .seats: model.destination = .seats
        case .start: model.destination = nil
        }
    }

    /// Every page keeps the system title bar: across the bar each point is the bar itself, which drags the window
    /// and zooms it on a double click, or a toolbar button. No tab, scroll view or other page content is in it.
    @Test func eachPageHasATitleBarThatMovesTheWindow() async throws {
        let (model, _) = await Self.model()
        AppDefaults.store.set(true, forKey: "explorer.visible")
        AppDefaults.store.set("changes", forKey: "explorer.tab")
        defer { AppDefaults.store.set(false, forKey: "explorer.visible") }
        for page in Page.allCases {
            let window = ChromeWindow(model, dark: false)
            defer { window.close() }
            Self.show(page, in: model)
            await window.settle()

            #expect(window.window.styleMask.contains(.titled))
            #expect(window.window.isMovable)
            #expect(window.window.toolbar != nil)
            #expect(window.titleBarHeight >= 28, "\(page)")
            let samples = window.titleBarSamples()
            let content = samples.filter { $0.kind == .content }
            let moving = samples.filter { $0.kind == .titleBar }
            #expect(content.isEmpty, "\(page): page content in the title bar at x=\(content.map(\.x)) (\(content.map(\.view)))")
            #expect(Double(moving.count) >= Double(samples.count) * 0.75,
                    "\(page): \(moving.count) of \(samples.count) title bar points move the window")
        }

        // The session page shows the session's title in the bar instead of its tabs.
        let window = ChromeWindow(model, dark: false)
        defer { window.close() }
        Self.show(.session, in: model)
        await window.settle()
        #expect(window.window.title == "Fix the title bar")
    }

    /// The root layout with the right panel on Changes and on Files, light and dark, as images; and the pane edges
    /// read from the light images: one border-coloured line under the title bar, at the sidebar's edge, at the right
    /// panel's edge, and under the tab row and the panel's picker.
    @Test func paneEdgesAreOneLineOfTheBorderColour() async throws {
        let (model, _) = await Self.model()
        AppDefaults.store.set(true, forKey: "explorer.visible")
        AppDefaults.store.set(360.0, forKey: "explorer.width")
        defer {
            AppDefaults.store.set(false, forKey: "explorer.visible")
            AppDefaults.store.set("light", forKey: Appearance.key)
        }
        for tab in ["changes", "files"] {
            for dark in [false, true] {
                AppDefaults.store.set(tab, forKey: "explorer.tab")
                AppDefaults.store.set(dark ? "dark" : "light", forKey: Appearance.key)
                let window = ChromeWindow(model, dark: dark)
                defer { window.close() }
                Self.show(.session, in: model)
                await window.settle()
                let image = try window.writeImage("chrome-session-\(tab)-\(dark ? "dark" : "light")")
                guard !dark else { continue }

                let top = window.titleBarHeight
                let sidebarEdge: CGFloat = 300
                let panelEdge: CGFloat = 1320 - 360 - 1
                let headerLine = top + 1 + WorkspaceTabsView.paneHeaderHeight
                let points: [(String, CGFloat, CGFloat)] = [
                    ("under the title bar, over the sidebar", 150, top), ("under the title bar, over the main pane", 600, top),
                    ("sidebar edge", sidebarEdge, 500), ("right panel edge", panelEdge, 500),
                    ("under the tab row", 600, headerLine), ("under the panel picker", 1150, headerLine),
                ]
                // Zed's border in GitHub Light High Contrast, #454c54, comes out of the drawing as one dark grey;
                // every edge is that same grey, well apart from the white and pale grey surfaces beside it.
                let first = image.colour(atPoint: points[0].1, points[0].2)
                for (name, x, y) in points {
                    let colour = image.colour(atPoint: x, y)
                    print("CHROME \(tab) \(name) (\(Int(x)), \(Int(y))): \(colour)")
                    #expect(colour.near(first.r, first.g, first.b) && colour.r < 0x70 && colour.g < 0x70 && colour.b < 0x70,
                            "\(tab): \(name) at (\(x), \(y)) is \(colour)")
                }
            }
        }
        for page in [Page.inbox, .seats] {
            let window = ChromeWindow(model, dark: false)
            defer { window.close() }
            Self.show(page, in: model)
            await window.settle()
            _ = try window.writeImage("chrome-\(page)")
        }
    }
}

/// The root view in a titled window like the main scene's: a unified toolbar over full-size content.
@MainActor final class ChromeWindow {
    let window: NSWindow
    let hosting: NSHostingView<AnyView>

    init(_ model: AppModel, dark: Bool, stallRecorder: StallRecorder = .shared) {
        let frame = NSRect(x: 0, y: 0, width: 1320, height: 880)
        window = offscreenWindow(contentRect: frame,
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        hosting = NSHostingView(rootView: AnyView(RootView(stallRecorder: stallRecorder).environment(model).appTheme()))
        hosting.sceneBridgingOptions = [.toolbars, .title]
        window.contentView = hosting
    }

    var frameView: NSView { window.contentView!.superview! }

    func settle() async {
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(25))
            frameView.layoutSubtreeIfNeeded()
        }
    }

    var titleBarHeight: CGFloat { window.frame.height - window.contentLayoutRect.maxY }

    /// Draws the whole window, title bar included, and keeps a copy in the temporary directory.
    func writeImage(_ name: String) throws -> RenderedWindow {
        let view = frameView
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".png")
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: path)
        print("CHROME image \(path.path)")
        return RenderedWindow(bitmap: bitmap, scale: CGFloat(bitmap.pixelsWide) / view.bounds.width)
    }

    struct Sample {
        enum Kind { case titleBar, control, content }
        let x: CGFloat
        let view: String
        let kind: Kind
    }

    /// What a click finds across the middle of the title bar, every 10 points from past the window buttons.
    func titleBarSamples() -> [Sample] {
        let y = window.frame.height - titleBarHeight / 2
        return stride(from: CGFloat(90), to: window.frame.width - 4, by: 10).map { x in
            let hit = frameView.hitTest(NSPoint(x: x, y: y))
            return Sample(x: x, view: hit.map { "\(type(of: $0))" } ?? "nil", kind: Self.kind(hit))
        }
    }

    /// The title bar's own views move the window; a toolbar item is a control; anything else is page content.
    static func kind(_ view: NSView?) -> Sample.Kind {
        guard let view else { return .content }
        let titleBar = ["NSThemeFrame", "NSTitlebar", "NSToolbarView", "_NSToolbarFlexibleSpace", "_NSToolbarSpace",
                        "NSToolbarTitle", "_NSToolbarTitle", "NSToolbarPrimaryTitle"]
        let name = "\(type(of: view))"
        if titleBar.contains(where: name.hasPrefix) && view.mouseDownCanMoveWindow { return .titleBar }
        var ancestor: NSView? = view
        while let v = ancestor {
            if "\(type(of: v))".hasPrefix("NSToolbarItemViewer") { return .control }
            ancestor = v.superview
        }
        return .content
    }

    func close() {
        window.contentView = nil
        window.close()
    }
}

/// A drawn window, read by point from the top left.
struct RenderedWindow {
    let bitmap: NSBitmapImageRep
    let scale: CGFloat

    struct Colour: CustomStringConvertible {
        let r: Int, g: Int, b: Int
        var description: String { String(format: "#%02x%02x%02x", r, g, b) }
        func near(_ r: Int, _ g: Int, _ b: Int) -> Bool { abs(self.r - r) <= 16 && abs(self.g - g) <= 16 && abs(self.b - b) <= 16 }
    }

    func colour(atPoint x: CGFloat, _ yFromTop: CGFloat) -> Colour {
        let c = bitmap.colorAt(x: Int((x + 0.5) * scale), y: Int((yFromTop + 0.5) * scale))?.usingColorSpace(.sRGB)
        return Colour(r: Int((c?.redComponent ?? 0) * 255), g: Int((c?.greenComponent ?? 0) * 255), b: Int((c?.blueComponent ?? 0) * 255))
    }
}
