#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The inbox's index and reader, and Tab between panes, with real views in the inbox tests' window, which is never
/// put on screen. Each key goes first to the key monitor, as the application sends it, and to the window only when
/// the monitor returns it.
@MainActor @Suite(.serialized) struct InboxNavigationWindowTests {
    static func press(_ monitor: NavKeyMonitor, _ window: NSWindow, _ characters: String, keyCode: UInt16,
                      shift: Bool = false) async {
        let flags: NSEvent.ModifierFlags = shift ? [.shift] : []
        let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                    windowNumber: window.windowNumber, context: nil, characters: characters,
                                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
        if let event = monitor.handle(down) { window.sendEvent(event) }
        let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: flags, timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, characters: characters,
                                  charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
        window.sendEvent(up)
        await InboxKeyboardTests.settle()
    }

    static func tab(_ monitor: NavKeyMonitor, _ window: NSWindow, backward: Bool = false) async {
        await press(monitor, window, backward ? "\u{19}" : "\t", keyCode: NavKeyPress.tabKeyCode, shift: backward)
    }

    /// A key typed as text: its key code does not matter to the monitor in text mode.
    static func type(_ monitor: NavKeyMonitor, _ window: NSWindow, _ text: String) async {
        for c in text { await press(monitor, window, String(c), keyCode: 0) }
    }

    // MARK: Tab between panes

    /// A sidebar, a main pane with a text field, and a right pane with a list, each pane behind its anchor as the
    /// window puts them.
    private struct PanesFixture: View {
        let rightShown: Bool
        @State private var text = ""

        var body: some View {
            HStack(spacing: 0) {
                Color.white.frame(width: 240).background(NavPaneAnchor(pane: .sidebar))
                VStack {
                    TextField("Field", text: $text)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                if rightShown {
                    List(["one", "two", "three"], id: \.self) { Text($0) }
                        .frame(width: 300)
                        .background(NavPaneAnchor(pane: .right))
                }
            }
        }
    }

    @Test func tabAndShiftTabCycleTheSidebarTheMainPaneAndTheRightPanesList() async throws {
        let model = AppModel(testHosts: [])
        let (window, view) = await InboxKeyboardTests.show(PanesFixture(rightShown: true).environment(model))
        defer { window.contentView = nil }
        let monitor = NavKeyMonitor()
        monitor.register(window, model: model)
        let list = try #require(InboxKeyboardTests.find(NSTableView.self, in: view))
        window.makeFirstResponder(nil)
        model.keyboard.pane = .main

        // Main → right: the list takes the keyboard, which is text mode, so its own keys work.
        await Self.tab(monitor, window)
        #expect(model.keyboard.pane == .right)
        #expect(window.firstResponder === list)
        #expect(monitor.mode(of: window, controlHoldsKeys: false) == .text)
        // An arrow is the list's, not nav mode's.
        let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0,
                                    windowNumber: window.windowNumber, context: nil, characters: "\u{F701}",
                                    charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: NavKeyPress.downKeyCode)!
        #expect(monitor.handle(down) === down)

        // Right → sidebar, wrapping round; the list lets go of the keyboard.
        await Self.tab(monitor, window)
        #expect(model.keyboard.pane == .sidebar)
        #expect(window.firstResponder !== list)
        #expect(monitor.mode(of: window, controlHoldsKeys: false) == .nav)
        await Self.tab(monitor, window)
        #expect(model.keyboard.pane == .main)

        // Shift+Tab walks back: sidebar, then right.
        await Self.tab(monitor, window, backward: true)
        #expect(model.keyboard.pane == .sidebar)
        await Self.tab(monitor, window, backward: true)
        #expect(model.keyboard.pane == .right)
        #expect(window.firstResponder === list)

        // Esc in the list gives the keys to the main pane.
        await Self.press(monitor, window, "\u{1b}", keyCode: NavKeyPress.escapeKeyCode)
        #expect(model.keyboard.pane == .main)
        #expect(window.firstResponder !== list)
        #expect(monitor.mode(of: window, controlHoldsKeys: false) == .nav)

        // In a text field Tab keeps its meaning: the monitor returns it to the window.
        let field = try #require(InboxKeyboardTests.find(NSTextField.self, in: view))
        window.makeFirstResponder(field)
        #expect(monitor.mode(of: window, controlHoldsKeys: false) == .text)
        let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                   windowNumber: window.windowNumber, context: nil, characters: "\t",
                                   charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: NavKeyPress.tabKeyCode)!
        #expect(monitor.handle(tab) === tab)
        #expect(model.keyboard.pane == .main)
    }

    @Test func withoutTheRightPaneTabGoesBetweenTheSidebarAndTheMainPane() async throws {
        let model = AppModel(testHosts: [])
        let (window, _) = await InboxKeyboardTests.show(PanesFixture(rightShown: false).environment(model))
        defer { window.contentView = nil }
        let monitor = NavKeyMonitor()
        monitor.register(window, model: model)
        window.makeFirstResponder(nil)
        model.keyboard.pane = .main
        await Self.tab(monitor, window)
        #expect(model.keyboard.pane == .sidebar)
        await Self.tab(monitor, window)
        #expect(model.keyboard.pane == .main)
        await Self.tab(monitor, window, backward: true)
        #expect(model.keyboard.pane == .sidebar)
    }

    // MARK: The index and the reader

    /// The inbox in the window, read from `plugin`, with the monitor on it.
    static func inbox(_ plugin: any InboxTransport) async -> (AppModel, NavKeyMonitor, NSWindow, NSView) {
        let model = await InboxNavigationTests.model(plugin)
        let (window, view) = await InboxKeyboardTests.show(InboxView(model: model).environment(model))
        let monitor = NavKeyMonitor()
        monitor.register(window, model: model)
        window.makeFirstResponder(nil)
        return (model, monitor, window, view)
    }

    @Test func resizingAndChangingListsKeepOneSetOfControlsAndOneProjectMenu() async throws {
        let seats: [JSONValue] = (0..<80).map { number in
            ["assignmentId": .string("p-\(number)"), "name": .string("Project \(number)"), "state": "active"]
        }
        let plugin = FakeInboxPlugin(["list": ["seats": .array(seats), "conversations": []]])
        let model = await InboxNavigationTests.model(plugin)
        let probe = InboxBuildProbe(model.inbox)
        InboxBuildProbe.recording = probe
        InboxColumnProbe.recording = true
        InboxColumnProbe.frames.removeAll()
        let rect = NSRect(x: 0, y: 0, width: 479, height: 600)
        let window = offscreenWindow(contentRect: rect, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer {
            InboxBuildProbe.recording = nil
            InboxColumnProbe.recording = false
            InboxColumnProbe.frames.removeAll()
            window.contentView = nil
            window.close()
        }
        let view = NSHostingView(rootView: InboxView(model: model).environment(model))
        view.sizingOptions = []
        window.contentView = view
        view.frame = rect
        view.layoutSubtreeIfNeeded()
        await InboxKeyboardTests.settle()
        try #require(probe.headers > 0)
        try #require(probe.menus > 0)
        try #require(probe.sortMenus > 0)
        let menus = probe.menus
        let entries = probe.entries
        let sortMenus = probe.sortMenus

        // Both widths use the same menus even when Archive adds its own filter. Narrow, Archive's first row has no
        // room for the sort menu, which starts the second, before the search field.
        model.inbox.showDone = true
        await InboxKeyboardTests.settle()
        let narrowProject = try #require(InboxColumnProbe.frames[.project])
        let narrowSort = try #require(InboxColumnProbe.frames[.sort])
        let narrowSearch = try #require(InboxColumnProbe.frames[.search])
        #expect(narrowSearch.minY > narrowProject.maxY)
        #expect(narrowSort.minY > narrowProject.maxY)
        #expect(abs(narrowSort.midY - narrowSearch.midY) < 2)
        #expect(narrowSort.maxX < narrowSearch.minX)
        window.setContentSize(NSSize(width: 1100, height: 600))
        view.layoutSubtreeIfNeeded()
        await InboxKeyboardTests.settle()
        model.inbox.showDone = false
        await InboxKeyboardTests.settle()
        // Wide, one row: the lists, the sort menu beside the project menu, then the actions.
        let wideProject = try #require(InboxColumnProbe.frames[.project])
        let wideSort = try #require(InboxColumnProbe.frames[.sort])
        let wideSearch = try #require(InboxColumnProbe.frames[.search])
        #expect(abs(wideSearch.midY - wideProject.midY) < 2)
        #expect(abs(wideSort.midY - wideProject.midY) < 2)
        #expect(wideProject.maxX < wideSort.minX && wideSort.maxX < wideSearch.minX)
        #expect(probe.headers >= 3)
        #expect(probe.lists == probe.headers)
        #expect(probe.actions == probe.headers)
        #expect(probe.menus == menus)
        #expect(probe.entries == entries)
        #expect(probe.sortMenus == sortMenus)

        // A change of sort redraws the sort menu and leaves the project menu alone.
        model.inbox.sort = .oldest
        defer { model.inbox.sort = .newest }
        #expect(await InboxKeyboardTests.until { probe.sortMenus > sortMenus })
        #expect(probe.menus == menus)

        // Make sure the picker still observes a real change of directory.
        await plugin.set("list", ["seats": .array(Array(seats.prefix(79))), "conversations": []])
        await model.inbox.refresh(target: "winbox", client: model.inboxClient())
        #expect(await InboxKeyboardTests.until { probe.menus > menus })
    }

    /// The narrowest header he gets: a 1,120-point window with the 300-point sidebar and the 520-point Files panel open
    /// leaves the inbox's page 298 points, and its column 266. The sort menu gives up its text rather than push a
    /// control out of the column or over another: in the inbox every control stays inside, and in Archive the sort
    /// menu, the search field and Write do. Archive's first row, with its own filter beside the project menu, needs
    /// more than 266 points whatever the sort menu does, so this test does not hold the project menu to the column
    /// there.
    @Test func theHeaderFitsA266PointColumnWithFilesOpen() async throws {
        let seats: [JSONValue] = (0..<80).map { number in
            ["assignmentId": .string("p-\(number)"), "name": .string("Project \(number)"), "state": "active"]
        }
        let plugin = FakeInboxPlugin(["list": ["seats": .array(seats), "conversations": []]])
        let model = await InboxNavigationTests.model(plugin)
        model.toggleInboxFilePanel()
        try #require(model.inbox.files.isOpen)
        let probe = InboxBuildProbe(model.inbox)
        InboxBuildProbe.recording = probe
        InboxColumnProbe.recording = true
        InboxColumnProbe.frames.removeAll()
        // The page, the panel's 1-point divider and the panel.
        let page: CGFloat = 298
        let rect = NSRect(x: 0, y: 0, width: page + PaneDivider.thickness + 520, height: 600)
        let window = offscreenWindow(contentRect: rect, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer {
            InboxBuildProbe.recording = nil
            InboxColumnProbe.recording = false
            InboxColumnProbe.frames.removeAll()
            window.contentView = nil
            window.close()
            if model.inbox.files.isOpen { model.toggleInboxFilePanel() }
        }
        let view = NSHostingView(rootView: InboxView(model: model).environment(model))
        view.sizingOptions = []
        window.contentView = view
        view.frame = rect
        view.layoutSubtreeIfNeeded()
        await InboxKeyboardTests.settle()

        // The column runs from the page's 16-point margin to 16 points short of the divider.
        let column = (left: CGFloat(16), right: page - 16)
        #expect(column.right - column.left == 266)
        func checkFit(_ list: String, inside: [InboxColumnProbe.Target]) throws {
            let sort = try #require(InboxColumnProbe.frames[.sort], "\(list) sort")
            for target in inside {
                let frame = try #require(InboxColumnProbe.frames[target], "\(list) \(target)")
                #expect(frame.minX >= column.left - 0.5, "\(list) \(target) \(frame)")
                #expect(frame.maxX <= column.right + 0.5, "\(list) \(target) \(frame)")
            }
            for target in [InboxColumnProbe.Target.project, .search, .write] {
                let frame = try #require(InboxColumnProbe.frames[target], "\(list) \(target)")
                #expect(!sort.insetBy(dx: 0.5, dy: 0.5).intersects(frame), "\(list) sort \(sort) covers \(target) \(frame)")
            }
        }
        try checkFit("Inbox", inside: [.project, .sort, .search, .write])
        let sortMenus = probe.sortMenus
        model.inbox.showDone = true
        await InboxKeyboardTests.settle()
        view.layoutSubtreeIfNeeded()
        try checkFit("Archive", inside: [.sort, .search, .write])
        // Choosing a form for the width is layout, not a new menu.
        #expect(probe.sortMenus == sortMenus)
        model.inbox.showDone = false
    }

    @Test func quietPollSidebarAndDraftChangesLeaveTheIndexMounted() async throws {
        let (model, host) = InboxFirstLaunchTests.launchModel()
        let id = "quiet-index"
        let full: JSONValue = ["kind": "full", "token": "a", "seats": [],
                               "conversations": [["id": .string(id), "state": "waiting_on_you"]]]
        let plugin = FakeInboxPlugin(["list": full])
        let client = InboxClient(transport: plugin)
        await model.inbox.refresh(target: host.id, client: client)
        model.destination = .inbox
        let probe = InboxBuildProbe(model.inbox)
        InboxBuildProbe.recording = probe
        let (window, _) = await InboxKeyboardTests.show(InboxView(model: model).environment(model))
        defer {
            InboxBuildProbe.recording = nil
            window.contentView = nil
            model.inbox.drafts.setReply("", for: id)
        }
        try #require(await InboxKeyboardTests.until { probe.rows > 0 })
        await InboxKeyboardTests.settle()
        let index = probe.index
        let rows = probe.rows
        let headers = probe.headers

        await plugin.set("list", ["kind": "unchanged", "token": "a"])
        await model.inbox.refresh(target: host.id, client: client)
        host.agents["mine"] = InboxModelTests.session("mine", ["status": "running"])
        await InboxKeyboardTests.settle()
        #expect(await plugin.calls.count == 2)
        #expect(probe.index == index)
        #expect(probe.rows == rows)

        // A reader status shares the published groups with the index, even when no row changed.
        model.inboxGroups.seatStatuses[id] = .midTurn
        model.inbox.drafts.setReply("A", for: id)
        await InboxKeyboardTests.settle()
        model.inbox.drafts.setReply("AB", for: id)
        await InboxKeyboardTests.settle()
        #expect(probe.index == index)
        #expect(probe.headers == headers)
        #expect(probe.rows == rows)
    }

    @Test func typingAReplyUpdatesTheComposerAlone() async throws {
        let id = "typing"
        let plugin = IndexInboxPlugin([InboxNavigationTests.conversation(id, "waiting_on_you", "12:00")])
        let model = await InboxNavigationTests.model(plugin)
        model.inbox.drafts.setReply("", for: id)
        await model.inbox.select(id, client: model.inboxClient())
        let probe = InboxBuildProbe(model.inbox)
        InboxBuildProbe.recording = probe
        let (window, view) = await InboxKeyboardTests.show(InboxView(model: model).environment(model))
        defer {
            InboxBuildProbe.recording = nil
            window.contentView = nil
            model.inbox.drafts.setReply("", for: id)
        }
        let monitor = NavKeyMonitor()
        monitor.register(window, model: model)
        window.makeFirstResponder(nil)
        await Self.press(monitor, window, "r", keyCode: 15)
        let editor = try #require(InboxKeyboardTests.editor(in: view))
        try #require(window.firstResponder === editor)
        try #require(probe.reader > 0)
        let reader = probe.reader
        let composer = probe.composer
        await Self.type(monitor, window, "abc")
        #expect(model.inbox.drafts.reply(id) == "abc")
        #expect(probe.composer > composer)
        #expect(probe.reader == reader)
    }

    @Test func archiveAndSearchMountOnePageAndQuietPollsLeaveItAlone() async throws {
        let rows: [JSONValue] = (0..<1026).map { number in
            ["id": .string("thread-\(number)"), "subject": .string("Needle \(number)"), "state": "closed"]
        }
        let plugin = InboxScopePlugin(
            recent: ["kind": "full", "token": "a", "conversations": .array(Array(rows.prefix(100))), "seats": []],
            history: ["kind": "full", "token": "h", "conversations": .array(rows), "seats": []])
        InboxColumnProbe.recording = true
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer {
            window.contentView = nil
            InboxColumnProbe.recording = false
            InboxColumnProbe.frames.removeAll()
        }
        let client = try #require(model.inboxClient())
        model.showInboxList(archive: true)
        await plugin.setRecent(["kind": "unchanged", "token": "a"])
        await model.inbox.refresh(target: "winbox", client: client)
        await model.inbox.waitForHistory()
        await plugin.setHistory(["kind": "unchanged", "token": "h"])
        await model.inbox.refresh(target: "winbox", client: client)
        await model.inbox.waitForHistory()
        try #require(await InboxKeyboardTests.until { model.inboxGroups.index.waiting.count == 1026 })
        #expect(model.inbox.visibleRows(model.inboxGroups.index).count == 240)
        #expect(model.inbox.pageTarget(model.inboxGroups.index, older: true) == "c:thread-240")

        model.keyboard.inboxRow = "c:thread-239"
        await InboxKeyboardTests.settle()
        await Self.press(monitor, window, "j", keyCode: 38)
        try #require(await InboxKeyboardTests.until {
            view.layoutSubtreeIfNeeded()
            return model.inbox.pageStart == 240 && InboxColumnProbe.frames[.indexRow("c:thread-240")] != nil
        })
        await Self.press(monitor, window, "k", keyCode: 40)
        #expect(model.inbox.pageStart == 0)
        #expect(model.keyboard.inboxRow == "c:thread-239")

        // Search still walks the entire Archive when the inbox is selected.
        model.showInboxList(archive: false)
        model.inbox.filter = "Needle"
        try #require(await InboxKeyboardTests.until {
            model.inboxGroups.index.waiting.last?.searchLocation == .archive
                && model.inboxGroups.index.waiting.count == 1026
        })
        model.keyboard.inboxRow = "c:thread-1025"
        try #require(await InboxKeyboardTests.until { model.inbox.pageStart == 960 })
        #expect(model.inbox.visibleRows(model.inboxGroups.index).count == 66)
        #expect(model.inbox.pageTarget(model.inboxGroups.index, older: true) == nil)
        #expect(model.inbox.pageTarget(model.inboxGroups.index, older: false) == "c:thread-720")

        nonisolated(unsafe) var changed = false
        withObservationTracking {
            _ = model.inbox.list
            _ = model.inbox.archive
            _ = model.inbox.projects
            _ = model.inboxGroups
            _ = model.inbox.pageStart
        } onChange: { changed = true }
        await model.inbox.refresh(target: "winbox", client: client)
        await model.inbox.waitForHistory()
        await InboxKeyboardTests.settle()
        #expect(!changed)
        model.inbox.filter = "Needle 1025"
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids == ["c:thread-1025"] })
        #expect(model.inbox.pageStart == 0)
    }

    /// About as much Archive as he has: 1,330 closed conversations from three seats, thread-0 the newest.
    static func largeArchive() -> InboxScopePlugin {
        let start = Date(timeIntervalSince1970: 1_798_000_000)
        let format = ISO8601DateFormatter()
        let rows: [JSONValue] = (0..<1330).map { number in
            ["id": .string("thread-\(number)"), "subject": .string("Needle \(number)"), "seat": .string("Seat \(number % 3)"),
             "state": "closed", "updatedAt": .string(format.string(from: start.addingTimeInterval(-60 * Double(number))))]
        }
        return InboxScopePlugin(
            recent: ["kind": "full", "token": "a", "conversations": .array(Array(rows.prefix(100))), "seats": []],
            history: ["kind": "full", "token": "h", "conversations": .array(rows), "seats": []])
    }

    @Test func projectSortPagesALargeArchiveUnderHeadingsAndAQuietPollBuildsNothing() async throws {
        let plugin = Self.largeArchive()
        InboxColumnProbe.recording = true
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer {
            InboxBuildProbe.recording = nil
            window.contentView = nil
            InboxColumnProbe.recording = false
            InboxColumnProbe.frames.removeAll()
            model.inbox.sort = .newest
        }
        let client = try #require(model.inboxClient())
        model.showInboxList(archive: true)
        await plugin.setRecent(["kind": "unchanged", "token": "a"])
        await model.inbox.refresh(target: "winbox", client: client)
        await model.inbox.waitForHistory()
        await plugin.setHistory(["kind": "unchanged", "token": "h"])
        await model.inbox.refresh(target: "winbox", client: client)
        await model.inbox.waitForHistory()
        try #require(await InboxKeyboardTests.until { model.inboxGroups.index.waiting.count == 1330 })

        // Seat 0 holds 444 rows, Seats 1 and 2 443 each; the first page is Seat 0's first 240.
        model.inbox.sort = .project
        try #require(await InboxKeyboardTests.until {
            model.inboxGroups.index.sort == .project && model.inboxGroups.index.waitingGroups.count == 3
        })
        let index = model.inboxGroups.index
        #expect(index.waitingGroups.map(\.rows) == [0..<444, 444..<887, 887..<1330])
        #expect(model.inbox.visibleRows(index).count == 240)
        #expect(model.inbox.visibleGroups(index) == [InboxIndexGroup(heading: .project("Seat 0"), rows: 0..<240)])
        #expect(await InboxKeyboardTests.until {
            view.layoutSubtreeIfNeeded()
            return InboxColumnProbe.frames[.groupHeading("Seat 0", withCoFounder: false)] != nil
        })

        // j from the page's last row turns the page: Seat 0's heading again at its top, then Seat 1's.
        let last = index.waiting[239].id
        let first = index.waiting[240].id
        model.keyboard.inboxRow = last
        await InboxKeyboardTests.settle()
        InboxColumnProbe.frames.removeAll()
        await Self.press(monitor, window, "j", keyCode: 38)
        try #require(await InboxKeyboardTests.until {
            view.layoutSubtreeIfNeeded()
            return model.inbox.pageStart == 240 && InboxColumnProbe.frames[.indexRow(first)] != nil
        })
        #expect(model.keyboard.inboxRow == first)
        #expect(model.inbox.visibleGroups(index) == [InboxIndexGroup(heading: .project("Seat 0"), rows: 240..<444),
                                                     InboxIndexGroup(heading: .project("Seat 1"), rows: 444..<480)])
        #expect(model.inbox.pageTarget(index, older: false) == index.waiting[0].id)
        await Self.press(monitor, window, "k", keyCode: 40)
        #expect(model.inbox.pageStart == 0)
        #expect(model.keyboard.inboxRow == last)

        // A quiet poll builds no menu, heading or row again, and publishes nothing.
        await InboxKeyboardTests.settle()
        let probe = InboxBuildProbe(model.inbox)
        InboxBuildProbe.recording = probe
        nonisolated(unsafe) var changed = false
        withObservationTracking {
            _ = model.inbox.list
            _ = model.inbox.archive
            _ = model.inbox.projects
            _ = model.inboxGroups
            _ = model.inbox.pageStart
        } onChange: { changed = true }
        await model.inbox.refresh(target: "winbox", client: client)
        await model.inbox.waitForHistory()
        await InboxKeyboardTests.settle()
        #expect(!changed)
        #expect(probe.index == 0)
        #expect(probe.headers == 0)
        #expect(probe.menus == 0)
        #expect(probe.sortMenus == 0)
        #expect(probe.headings == 0)
        #expect(probe.rows == 0)
        InboxBuildProbe.recording = nil

        // Changing the sort keeps the highlighted conversation highlighted and brings it into view: Seat 0's 101st
        // row is thread-300, the 301st newest, on the second page of newest first.
        let kept = index.waiting[100].id
        #expect(kept == "c:thread-300")
        model.keyboard.inboxRow = kept
        await InboxKeyboardTests.settle()
        InboxColumnProbe.frames.removeAll()
        model.inbox.sort = .newest
        try #require(await InboxKeyboardTests.until {
            view.layoutSubtreeIfNeeded()
            return model.inboxGroups.index.sort == .newest && model.inbox.pageStart == 240
                && InboxColumnProbe.frames[.indexRow(kept)] != nil
        })
        #expect(model.keyboard.inboxRow == kept)
        #expect(model.inbox.visibleGroups(model.inboxGroups.index) == [InboxIndexGroup(heading: .untitled, rows: 240..<480)])

        // Search holds the choice: every match under its seat.
        model.inbox.sort = .project
        model.inbox.filter = "Needle"
        try #require(await InboxKeyboardTests.until {
            let results = model.inboxGroups.index
            return results.waiting.count == 1330 && results.waiting.last?.searchLocation == .archive
                && results.sort == .project
        })
        #expect(model.inboxGroups.index.waitingGroups.map(\.heading) == [.project("Seat 0"), .project("Seat 1"), .project("Seat 2")])
    }

    @Test func theInboxAndArchiveButtonsMarkAndShowTheirLists() async throws {
        InboxListButtonProbe.recording = true
        let (model, monitor, window, _) = await Self.inbox(InboxNavigationTests.plugin())
        defer {
            window.contentView = nil
            InboxListButtonProbe.recording = false
            InboxListButtonProbe.buttons.removeAll()
        }
        func selectedButtonShowsDone(_ done: Bool) -> Bool {
            InboxListButtonProbe.buttons[done]?.selected == true
                && InboxListButtonProbe.buttons[!done]?.selected == false
        }
        func pressListButton(showsDone: Bool) throws {
            let button = try #require(InboxListButtonProbe.buttons[showsDone])
            button.press()
        }

        let openRows = ["c:b", "c:a", "c:d", "c:c"]
        #expect(model.inboxGroups.index.ids == openRows)
        try #require(await InboxKeyboardTests.until { selectedButtonShowsDone(false) })

        await Self.press(monitor, window, "/", keyCode: 44)
        try #require(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .text })
        await Self.type(monitor, window, "engine")
        try #require(await InboxKeyboardTests.until { model.inbox.filter == "engine" })
        try pressListButton(showsDone: true)
        #expect(model.inbox.filter.isEmpty)
        #expect(await InboxKeyboardTests.until { Self.mainPaneHoldsTheKeys(model, monitor, window) })
        try #require(await InboxKeyboardTests.until { model.inboxGroups.index.ids == ["c:x"] })
        try #require(await InboxKeyboardTests.until { selectedButtonShowsDone(true) })

        // No response: x is closed, so it has no place there; All shows it again.
        model.inbox.archiveFilter = .noResponse
        try #require(await InboxKeyboardTests.until { model.inboxGroups.index.ids.isEmpty })
        model.inbox.archiveFilter = .all
        try #require(await InboxKeyboardTests.until { model.inboxGroups.index.ids == ["c:x"] })

        // Pressing the selected button leaves the list and the row highlight alone.
        model.keyboard.inboxRow = "c:x"
        try pressListButton(showsDone: true)
        await InboxKeyboardTests.settle()
        #expect(model.inboxGroups.index.ids == ["c:x"])
        #expect(model.keyboard.inboxRow == "c:x")

        try pressListButton(showsDone: false)
        try #require(await InboxKeyboardTests.until { model.inboxGroups.index.ids == openRows })
        #expect(await InboxKeyboardTests.until { selectedButtonShowsDone(false) })
    }

    @Test func slashTypesInTheFilterEscClearsItAndReturnKeepsIt() async throws {
        // Subjects with no word in common, as "Subject b" would match "b" in every subject.
        let (model, monitor, window, _) = await Self.inbox(IndexInboxPlugin([
            InboxNavigationTests.conversation("a", "waiting_on_you", "10:00", subject: "Deload week"),
            InboxNavigationTests.conversation("b", "waiting_on_you", "12:00", subject: "Bench numbers"),
            InboxNavigationTests.conversation("c", "waiting_on_you", "11:00", subject: "Squat plan", to: InboxRecordTests.coFounderRecipient),
            InboxNavigationTests.conversation("d", "waiting_on_you", "13:00", subject: "Release notes", to: InboxRecordTests.coFounderRecipient),
        ]))
        defer { window.contentView = nil; model.inbox.filter = "" }
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids.count == 4 })

        // / puts the keyboard in the filter; what follows is text, j included.
        await Self.press(monitor, window, "/", keyCode: 44)
        #expect(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .text })
        await Self.type(monitor, window, "jb")
        #expect(await InboxKeyboardTests.until { model.inbox.filter == "jb" })
        #expect(model.keyboard.inboxRow == nil)
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids.isEmpty })

        // Esc clears it and returns to nav mode.
        await Self.press(monitor, window, "\u{1b}", keyCode: NavKeyPress.escapeKeyCode)
        #expect(await InboxKeyboardTests.until { model.inbox.filter.isEmpty })
        #expect(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .nav })
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids.count == 4 })

        // Esc also exits an already empty field.
        await Self.press(monitor, window, "/", keyCode: 44)
        try #require(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .text })
        await Self.press(monitor, window, "\u{1b}", keyCode: NavKeyPress.escapeKeyCode)
        #expect(model.inbox.filter.isEmpty)
        #expect(await InboxKeyboardTests.until { Self.mainPaneHoldsTheKeys(model, monitor, window) })

        // Return keeps the filter and gives the rows the keys.
        await Self.press(monitor, window, "/", keyCode: 44)
        #expect(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .text })
        await Self.type(monitor, window, "bench num")
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids == ["c:b"] })
        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode)
        #expect(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .nav })
        #expect(model.inbox.filter == "bench num")
        await Self.press(monitor, window, "j", keyCode: 38)
        #expect(model.keyboard.inboxRow == "c:b")
    }

    @Test func explicitArrivalsClearTheSearchButReadingResultsKeepsIt() async throws {
        let plugin = IndexInboxPlugin([
            InboxNavigationTests.conversation("inbox", "waiting_on_you", "12:00", subject: "Release notes"),
            InboxNavigationTests.conversation("archive", "closed", "11:00", subject: "Release checklist"),
        ])
        let (model, monitor, window, _) = await Self.inbox(plugin)
        defer { window.contentView = nil }

        // Open a result as a click does. j and k then walk both lists' results.
        await Self.press(monitor, window, "/", keyCode: 44)
        try #require(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .text })
        await Self.type(monitor, window, "release")
        try #require(await InboxKeyboardTests.until { model.inboxGroups.index.conversationIds == ["inbox", "archive"] })
        let row = try #require(model.inboxGroups.index.rows.first)
        model.openInboxRow(row)
        try #require(await InboxKeyboardTests.until { model.inbox.open?.id == "inbox" })
        #expect(model.inbox.filter == "release")
        await Self.press(monitor, window, "j", keyCode: 38)
        try #require(await InboxKeyboardTests.until { model.inbox.open?.id == "archive" })
        #expect(model.inbox.filter == "release")
        await Self.press(monitor, window, "k", keyCode: 40)
        try #require(await InboxKeyboardTests.until { model.inbox.open?.id == "inbox" })
        #expect(model.inbox.filter == "release")

        await Self.press(monitor, window, "a", keyCode: 0)
        #expect(model.inbox.showDone)
        #expect(model.inbox.filter.isEmpty)
        #expect(Self.mainPaneHoldsTheKeys(model, monitor, window))
        try #require(await InboxKeyboardTests.until { model.inboxGroups.index.conversationIds == ["archive"] })

        await Self.press(monitor, window, "/", keyCode: 44)
        try #require(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .text })
        await Self.type(monitor, window, "release")
        try #require(await InboxKeyboardTests.until { model.inboxGroups.index.conversationIds == ["inbox", "archive"] })
        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode)
        try #require(await InboxKeyboardTests.until { Self.mainPaneHoldsTheKeys(model, monitor, window) })
        await Self.press(monitor, window, "i", keyCode: 34)
        #expect(!model.inbox.showDone)
        #expect(model.inbox.filter.isEmpty)
        #expect(Self.mainPaneHoldsTheKeys(model, monitor, window))

        // The sidebar's Inbox action also dismisses an empty field that holds the keyboard.
        await Self.press(monitor, window, "/", keyCode: 44)
        try #require(await InboxKeyboardTests.until { monitor.mode(of: window, controlHoldsKeys: false) == .text })
        model.openInbox()
        #expect(model.inbox.filter.isEmpty)
        #expect(await InboxKeyboardTests.until { Self.mainPaneHoldsTheKeys(model, monitor, window) })
    }

    @Test func theReaderTakesTheWholePaneAndItsKeysThroughTheMonitor() async throws {
        let plugin = InboxNavigationTests.plugin()
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer { window.contentView = nil }
        model.inbox.drafts.setReply("", for: "b")
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids.count == 4 })

        // Enter opens b, the card, in place of the index.
        await Self.press(monitor, window, "j", keyCode: 38)
        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode)
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "b" })
        #expect(await InboxKeyboardTests.until { InboxRowProbe.frames["b-m-3"] != nil })
        // The reader's messages span the pane: no list beside them.
        let scroll = try #require(InboxSwitchingTests.conversationScroll(in: view))
        #expect(scroll.convert(scroll.bounds, to: nil).minX < 1)
        #expect(scroll.frame.width > 1000)

        // r: the reply box; Esc: back to nav mode with the draft kept.
        let editor = try #require(InboxKeyboardTests.editor(in: view))
        await Self.press(monitor, window, "r", keyCode: 15)
        #expect(await InboxKeyboardTests.until { window.firstResponder === editor })
        await Self.type(monitor, window, "ok")
        #expect(await InboxKeyboardTests.until { editor.string == "ok" })
        await Self.press(monitor, window, "\u{1b}", keyCode: NavKeyPress.escapeKeyCode)
        #expect(await InboxKeyboardTests.until { window.firstResponder !== editor })
        #expect(model.inbox.drafts.reply("b") == "ok")
        model.inbox.drafts.setReply("", for: "b")

        // 2 answers the card at once; the plugin closes it and the index comes back with a, the conversation
        // after b, highlighted.
        await Self.press(monitor, window, "2", keyCode: 19)
        #expect(await plugin.calls.contains { $0.method == "answer" && $0.input["option"] == .number(2) })
        #expect(await InboxKeyboardTests.until { model.inbox.selection == nil })
        #expect(model.keyboard.inboxRow == "c:a")
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.conversationIds == ["a", "d", "c"] })
        #expect(await InboxKeyboardTests.until { InboxKeyboardTests.editor(in: view) == nil })
    }

    @Test func spacePagesALongMessageAndTheArrowsScrollByLines() async throws {
        let long = String(repeating: "A line of a long report that wraps across the reading column. ", count: 120)
        var conversation = InboxNavigationTests.conversation("l", "waiting_on_you", "09:00")
        conversation.messages = [
            .object(["id": "l-m-1", "from": "Engine", "text": .string(long)]),
            .object(["id": "l-m-2", "from": "Engine", "text": .string(long)]),
        ]
        let (model, monitor, window, view) = await Self.inbox(IndexInboxPlugin([conversation]))
        defer { window.contentView = nil }
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids == ["c:l"] })
        await Self.press(monitor, window, "j", keyCode: 38)
        await Self.press(monitor, window, "o", keyCode: 31)
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "l" })
        #expect(await InboxKeyboardTests.until { InboxSwitchingTests.conversationScroll(in: view)?.documentView?.frame.height ?? 0 > 1500 })
        let scroll = try #require(InboxSwitchingTests.conversationScroll(in: view))
        func offset() -> CGFloat { scroll.contentView.bounds.minY }
        func last() -> CGFloat { (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height }
        #expect(await InboxKeyboardTests.until { last() - offset() < 32 }, "opens at the newest message")
        let viewport = scroll.contentView.bounds.height

        // Shift+Space pages up most of a screen; Space pages back down.
        let bottom = offset()
        await Self.press(monitor, window, " ", keyCode: NavKeyPress.spaceKeyCode, shift: true)
        #expect(await InboxKeyboardTests.until { abs(bottom - offset() - NavKeys.readerPage * viewport) < 4 },
                "\(bottom) → \(offset()) in \(viewport)")
        await Self.press(monitor, window, " ", keyCode: NavKeyPress.spaceKeyCode)
        #expect(await InboxKeyboardTests.until { abs(offset() - bottom) < 4 }, "\(offset()) vs \(bottom)")

        // Up scrolls a few lines up and Down back; neither leaves the conversation.
        await Self.press(monitor, window, "\u{F700}", keyCode: NavKeyPress.upKeyCode)
        #expect(await InboxKeyboardTests.until { abs(bottom - offset() - NavKeys.lineStep) < 4 }, "\(bottom) → \(offset())")
        await Self.press(monitor, window, "\u{F701}", keyCode: NavKeyPress.downKeyCode)
        #expect(await InboxKeyboardTests.until { abs(offset() - bottom) < 4 }, "\(offset()) vs \(bottom)")
        #expect(model.inbox.selection == .conversation("l"))

        // g: the top; G: the newest message again.
        await Self.press(monitor, window, "g", keyCode: 5)
        #expect(await InboxKeyboardTests.until { offset() < 4 }, "\(offset())")
        await Self.press(monitor, window, "G", keyCode: 5, shift: true)
        #expect(await InboxKeyboardTests.until { last() - offset() < 4 }, "\(offset()) vs \(last())")
    }

    @Test func jOpensTheNextConversationAndIShowsTheIndex() async throws {
        let (model, monitor, window, view) = await Self.inbox(InboxNavigationTests.plugin())
        defer { window.contentView = nil }
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids == ["c:b", "c:a", "c:d", "c:c"] })

        // A click on b's row opens it, and the keyboard stays in nav mode with the reader holding the keys.
        let row = try #require(model.inboxGroups.index.rows.first { $0.id == "c:b" })
        model.openInboxRow(row)
        #expect(await InboxKeyboardTests.until { InboxRowProbe.frames["b-m-3"] != nil })
        #expect(monitor.mode(of: window, controlHoldsKeys: model.keyboard.controlHoldsKeys) == .nav)
        #expect(model.keyboard.pane == .main)

        // j: a, the next in the index, in the reader.
        await Self.press(monitor, window, "j", keyCode: 38)
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "a" })
        #expect(await InboxKeyboardTests.until { InboxRowProbe.frames["a-m-3"] != nil })
        #expect(model.navMainPage == .inboxReader)
        #expect(monitor.mode(of: window, controlHoldsKeys: model.keyboard.controlHoldsKeys) == .nav)

        // k: back to b.
        await Self.press(monitor, window, "k", keyCode: 40)
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "b" })

        // i: the index, with b highlighted.
        await Self.press(monitor, window, "i", keyCode: 34)
        #expect(await InboxKeyboardTests.until { model.inbox.selection == nil })
        #expect(model.navMainPage == .inbox)
        #expect(model.keyboard.inboxRow == "c:b")
        // The reader's reply box is gone with it.
        #expect(await InboxKeyboardTests.until { InboxKeyboardTests.editor(in: view) == nil })
    }

    @Test func theJohnSectionAndReaderNoteMountAndTheKeysCrossIntoTheSection() async throws {
        let plugin = IndexInboxPlugin([
            InboxNavigationTests.conversation("shared-card", "waiting_on_you", "12:00", card: true, to: "both"),
            InboxNavigationTests.conversation("seat-mail", "waiting_on_seat", "11:00"),
            InboxNavigationTests.conversation("exclusive-card", "waiting_on_you", "13:00", card: true,
                                              to: InboxRecordTests.coFounderRecipient),
        ])
        InboxColumnProbe.recording = true
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer {
            window.contentView = nil
            InboxColumnProbe.recording = false
            InboxColumnProbe.frames.removeAll()
        }

        // His card, then With John's heading and John's card; the mail waiting on a seat is in Archive, not here.
        let shared: InboxColumnProbe.Target = .indexRow("c:shared-card")
        let card: InboxColumnProbe.Target = .indexRow("c:exclusive-card")
        try #require(await InboxKeyboardTests.until {
            view.layoutSubtreeIfNeeded()
            return [shared, .coFounderSectionTitle, card].allSatisfy { InboxColumnProbe.frames[$0] != nil }
        })
        let title = try #require(InboxColumnProbe.frames[.coFounderSectionTitle])
        let sharedFrame = try #require(InboxColumnProbe.frames[shared])
        let cardFrame = try #require(InboxColumnProbe.frames[card])
        #expect(sharedFrame.minY < title.minY)
        #expect(title.minY < cardFrame.minY)
        #expect(InboxColumnProbe.frames[.indexRow("c:seat-mail")] == nil)
        #expect(model.inboxGroups.index.ids == ["c:shared-card", "c:exclusive-card"])

        let sharedRow = try #require(model.inboxGroups.index.waiting.first)
        model.openInboxRow(sharedRow)
        try #require(await InboxKeyboardTests.until { InboxColumnProbe.frames[.message("shared-card-m-3")] != nil })
        #expect(InboxColumnProbe.frames[.coFounderReaderNote] == nil)
        await Self.press(monitor, window, "j", keyCode: 38)
        try #require(await InboxKeyboardTests.until { InboxColumnProbe.frames[.coFounderReaderNote] != nil })
        #expect(model.inbox.open?.id == "exclusive-card")
        #expect(model.inbox.openQuestion?.options.map(\.n) == [1, 2])

        InboxColumnProbe.frames.removeValue(forKey: .coFounderReaderNote)
        await Self.press(monitor, window, "k", keyCode: 40)
        try #require(await InboxKeyboardTests.until { model.inbox.open?.id == "shared-card" })
        try #require(await InboxKeyboardTests.until { InboxColumnProbe.frames[.message("shared-card-m-3")] != nil })
        #expect(InboxColumnProbe.frames[.coFounderReaderNote] == nil)
        #expect(model.inbox.openQuestion?.options.map(\.n) == [1, 2])
    }

    // MARK: Sending moves the conversation to Archive and returns the keys to the index

    /// ⌘↵: the monitor returns it in text mode, and the window offers it as a key equivalent, as the application
    /// does, before the first responder sees it.
    static func commandReturn(_ monitor: NavKeyMonitor, _ window: NSWindow) async {
        let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                                    windowNumber: window.windowNumber, context: nil, characters: "\r",
                                    charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: NavKeyPress.returnKeyCode)!
        if let event = monitor.handle(down), !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
        await InboxKeyboardTests.settle()
    }

    /// Opens `id` as a click on its row does, then r and `text` in the reply box. Returns the reply box.
    static func replying(_ id: String, _ text: String, model: AppModel, monitor: NavKeyMonitor, window: NSWindow,
                         view: NSView) async throws -> NSTextView {
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids == ["c:b", "c:a", "c:d", "c:c"] })
        let row = try #require(model.inboxGroups.index.rows.first { $0.id == "c:" + id })
        model.openInboxRow(row)
        #expect(await InboxKeyboardTests.until { InboxRowProbe.frames[id + "-m-3"] != nil })
        let editor = try #require(InboxKeyboardTests.editor(in: view))
        await Self.press(monitor, window, "r", keyCode: 15)
        #expect(await InboxKeyboardTests.until { window.firstResponder === editor })
        await Self.type(monitor, window, text)
        #expect(await InboxKeyboardTests.until { editor.string == text })
        return editor
    }

    /// The main pane holds the keys: nav mode, nothing in Tab's order focused.
    static func mainPaneHoldsTheKeys(_ model: AppModel, _ monitor: NavKeyMonitor, _ window: NSWindow) -> Bool {
        monitor.mode(of: window, controlHoldsKeys: model.keyboard.controlHoldsKeys) == .nav
            && !model.keyboard.controlHoldsKeys && model.keyboard.pane == .main
    }

    /// After a send: the index, holding the keys in nav mode, with `row` highlighted and no reply box left.
    static func indexHoldsTheKeys(_ model: AppModel, _ monitor: NavKeyMonitor, _ window: NSWindow, _ view: NSView,
                                  highlighting row: String?) -> Bool {
        model.inbox.selection == nil && model.navMainPage == .inbox && model.keyboard.inboxRow == row
            && Self.mainPaneHoldsTheKeys(model, monitor, window) && InboxKeyboardTests.editor(in: view) == nil
    }

    @Test func aReplySentByKeyClosesItAndLeavesTheIndexHoldingTheKeys() async throws {
        let plugin = InboxNavigationTests.plugin()
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer { window.contentView = nil }
        let editor = try await Self.replying("a", "ok", model: model, monitor: monitor, window: window, view: view)

        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode, shift: true)
        #expect(await InboxKeyboardTests.until { editor.string == "ok\n" })
        #expect(await plugin.calls.allSatisfy { $0.method != "send" })
        await Self.type(monitor, window, "go")

        // Return sends, the conversation moves to Archive, and the index has the keys with d, the next row after a,
        // highlighted.
        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode)
        #expect(await InboxKeyboardTests.until { model.inbox.sends == 1 })
        #expect(await plugin.calls.contains { $0.method == "send" && $0.input["id"] == "a" && $0.input["text"] == "ok\ngo" })
        #expect(await InboxKeyboardTests.until { Self.indexHoldsTheKeys(model, monitor, window, view, highlighting: "c:d") })
        #expect(await plugin.calls.allSatisfy { $0.method != "close" })
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids == ["c:b", "c:d", "c:c"] })
        #expect(model.inbox.drafts.reply("a") == "")
        #expect(model.inbox.filter == "")

        // Enter at once opens d, with no letter typed anywhere; r starts its reply.
        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode)
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "d" })
        #expect(await InboxKeyboardTests.until { InboxRowProbe.frames["d-m-3"] != nil })
        #expect(InboxKeyboardTests.editor(in: view)?.string == "")
        #expect(model.inbox.drafts.reply("d") == "")
        await Self.press(monitor, window, "r", keyCode: 15)
        #expect(await InboxKeyboardTests.until { window.firstResponder is NSTextView })
    }

    @Test func writeBodySendsOnReturnAndKeepsShiftReturnAsANewline() async throws {
        let conversation = InboxNavigationTests.conversation("new", "waiting_on_seat", "12:00")
        let plugin = FakeInboxPlugin([
            "list": InboxModelTests.listJSON([]),
            "send": IndexInboxPlugin.json(conversation, messages: true),
        ])
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer {
            model.inbox.drafts.setNewMessage(InboxNewMessageDraft())
            window.contentView = nil
        }
        model.inbox.drafts.setNewMessage(InboxNewMessageDraft(seat: "Engine", subject: "Subject", text: "Ready"))
        model.inbox.newMessage()
        try #require(await InboxKeyboardTests.until { InboxKeyboardTests.editor(in: view) != nil })
        let editor = try #require(InboxKeyboardTests.editor(in: view))
        await Self.tab(monitor, window)
        try #require(await InboxKeyboardTests.until { (window.firstResponder as? NSTextView)?.isFieldEditor == true })
        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode)
        #expect(await plugin.calls.allSatisfy { $0.method != "send" })

        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: 0, length: 5))
        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode, shift: true)
        #expect(await InboxKeyboardTests.until { editor.string == "\n" })
        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode)
        #expect(editor.string == "\n")
        #expect(await plugin.calls.allSatisfy { $0.method != "send" })

        editor.setSelectedRange(NSRange(location: 0, length: 1))
        await Self.type(monitor, window, "ok")
        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode)
        #expect(await plugin.calls.contains { $0.method == "send" && $0.input["subject"] == "Subject" && $0.input["text"] == "ok" })
        // The new conversation is in Archive and the index has the keys.
        #expect(await InboxKeyboardTests.until { Self.indexHoldsTheKeys(model, monitor, window, view, highlighting: nil) })
        #expect(await plugin.calls.allSatisfy { $0.method != "close" })
    }

    @Test func commandReturnSendsAndKeepsTheReaderWithTheKeysInTheEmptiedReplyBox() async throws {
        let plugin = InboxNavigationTests.plugin()
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer { window.contentView = nil }
        let editor = try await Self.replying("a", "ok", model: model, monitor: monitor, window: window, view: view)

        // Command-Return sends: the reader stays on a, the box is empty and keeps the keys, in text mode.
        await Self.commandReturn(monitor, window)
        #expect(await InboxKeyboardTests.until { model.inbox.sends == 1 })
        #expect(await plugin.calls.contains { $0.method == "send" && $0.input["id"] == "a" && $0.input["text"] == "ok" })
        #expect(model.inbox.lastSendKind == .keeping)
        #expect(await InboxKeyboardTests.until { editor.string.isEmpty })
        #expect(model.inbox.selection == .conversation("a"))
        #expect(model.inbox.open?.messages.last?.text == "ok")
        #expect(InboxKeyboardTests.editor(in: view) === editor)
        #expect(window.firstResponder === editor)
        #expect(monitor.mode(of: window, controlHoldsKeys: model.keyboard.controlHoldsKeys) == .text)
        #expect(model.keyboard.inboxRow == "c:a")
        // a stays in the inbox, in its place by time.
        #expect(await InboxKeyboardTests.until { model.inboxGroups.waitingOnYou.contains { $0.id == "a" && $0.state == .waitingOnSeat } })
        #expect(model.inboxGroups.index.ids == ["c:b", "c:a", "c:d", "c:c"])

        // The next message is typed at once and goes the same way.
        await Self.type(monitor, window, "more")
        #expect(await InboxKeyboardTests.until { editor.string == "more" })
        await Self.commandReturn(monitor, window)
        #expect(await InboxKeyboardTests.until { model.inbox.sends == 2 })
        #expect(await plugin.calls.contains { $0.method == "send" && $0.input["text"] == "more" })
        #expect(await InboxKeyboardTests.until { editor.string.isEmpty })
        #expect(window.firstResponder === editor)

        // Return sends and archives as before: the index has the keys with d highlighted, and a is in Archive.
        await Self.type(monitor, window, "last")
        #expect(await InboxKeyboardTests.until { editor.string == "last" })
        await Self.press(monitor, window, "\r", keyCode: NavKeyPress.returnKeyCode)
        #expect(await InboxKeyboardTests.until { model.inbox.sends == 3 })
        #expect(model.inbox.lastSendKind == .archiving)
        #expect(await InboxKeyboardTests.until { Self.indexHoldsTheKeys(model, monitor, window, view, highlighting: "c:d") })
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids == ["c:b", "c:d", "c:c"] })
        #expect(model.inbox.kept.isEmpty)
        #expect(await plugin.calls.allSatisfy { $0.method != "close" })
    }

    @Test func commandReturnInANewMessageOpensItsReaderWithTheKeysInTheReplyBox() async throws {
        let conversation = InboxNavigationTests.conversation("new", "waiting_on_seat", "12:00")
        let plugin = FakeInboxPlugin([
            "list": InboxModelTests.listJSON([]),
            "send": IndexInboxPlugin.json(conversation, messages: true),
            "get": IndexInboxPlugin.json(conversation, messages: true),
        ])
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer {
            model.inbox.drafts.setNewMessage(InboxNewMessageDraft())
            window.contentView = nil
        }
        model.inbox.drafts.setNewMessage(InboxNewMessageDraft(seat: "Engine", subject: "Subject", text: "Ready"))
        model.inbox.newMessage()
        try #require(await InboxKeyboardTests.until { InboxKeyboardTests.editor(in: view) != nil })
        let form = try #require(InboxKeyboardTests.editor(in: view))
        window.makeFirstResponder(form)
        form.setSelectedRange(NSRange(location: 5, length: 0))

        await Self.commandReturn(monitor, window)
        #expect(await plugin.calls.contains { $0.method == "send" && $0.input["subject"] == "Subject" && $0.input["text"] == "Ready" })
        // The new conversation's reader replaces the form, with the keys in its empty reply box.
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "new" })
        #expect(await InboxKeyboardTests.until {
            guard let reply = InboxKeyboardTests.editor(in: view), reply !== form else { return false }
            return window.firstResponder === reply && reply.string.isEmpty
        })
        #expect(model.inbox.selection == .conversation("new"))
        #expect(model.inbox.lastSendKind == .keeping)
        #expect(model.inbox.replyFocusPending == nil)
        #expect(model.inbox.drafts.newMessage.isEmpty)
        #expect(monitor.mode(of: window, controlHoldsKeys: model.keyboard.controlHoldsKeys) == .text)
        #expect(model.keyboard.inboxRow == "c:new")
        // It shows in the inbox, not Archive.
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids == ["c:new"] })
        #expect(await plugin.calls.allSatisfy { $0.method != "close" })
    }

    @Test func aReplySentWithTheSendButtonLeavesTheIndexHoldingTheKeys() async throws {
        let plugin = InboxNavigationTests.plugin()
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer { window.contentView = nil }
        _ = try await Self.replying("a", "ok", model: model, monitor: monitor, window: window, view: view)

        // Tab to Send, which holds the keys, and Space presses it.
        await Self.tab(monitor, window)
        #expect(await InboxKeyboardTests.until { model.keyboard.controlHoldsKeys })
        await Self.press(monitor, window, " ", keyCode: NavKeyPress.spaceKeyCode)
        #expect(await InboxKeyboardTests.until { model.inbox.sends == 1 })
        #expect(await InboxKeyboardTests.until { Self.indexHoldsTheKeys(model, monitor, window, view, highlighting: "c:d") })
        #expect(model.inbox.drafts.reply("a") == "")

        // j at once moves the highlight.
        await Self.press(monitor, window, "j", keyCode: 38)
        #expect(await InboxKeyboardTests.until { model.keyboard.inboxRow == "c:c" })
    }

    @Test func anAnswerByItsButtonLeavesTheIndexHoldingTheKeys() async throws {
        let plugin = InboxNavigationTests.plugin()
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer { window.contentView = nil }
        _ = try await Self.replying("b", "note", model: model, monitor: monitor, window: window, view: view)

        // Shift+Tab from the reply box reaches the card's last option, 2; Space answers with the note.
        await Self.tab(monitor, window, backward: true)
        #expect(await InboxKeyboardTests.until { model.keyboard.controlHoldsKeys })
        await Self.press(monitor, window, " ", keyCode: NavKeyPress.spaceKeyCode)
        #expect(await InboxKeyboardTests.until { model.inbox.sends == 1 })
        #expect(await plugin.calls.contains { $0.method == "answer" && $0.input["option"] == .number(2) && $0.input["text"] == "note" })
        #expect(await InboxKeyboardTests.until { Self.indexHoldsTheKeys(model, monitor, window, view, highlighting: "c:a") },
                "holds \(model.keyboard.controlHoldsKeys) pane \(model.keyboard.pane) responder \(String(describing: window.firstResponder))")

        // o at once: a, the highlighted conversation.
        await Self.press(monitor, window, "o", keyCode: 31)
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "a" })
        #expect(model.inbox.drafts.reply("b") == "")
    }

    @Test func aFailedSendKeepsTheTextAndTheReplyBox() async throws {
        let plugin = InboxNavigationTests.plugin()
        await plugin.setFailingSends(true)
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer { window.contentView = nil }
        let editor = try await Self.replying("a", "ok", model: model, monitor: monitor, window: window, view: view)

        await Self.commandReturn(monitor, window)
        #expect(await InboxKeyboardTests.until { model.inbox.lastError != nil })
        #expect(await plugin.calls.contains { $0.method == "send" })
        #expect(model.inbox.sends == 0)

        // Still text mode in the reply box, with the text kept: j types a letter there and opens nothing. Nothing
        // is kept in the inbox, and the conversation is where it was.
        #expect(model.inbox.kept.isEmpty)
        #expect(model.inbox.selection == .conversation("a"))
        #expect(window.firstResponder === editor)
        #expect(monitor.mode(of: window, controlHoldsKeys: model.keyboard.controlHoldsKeys) == .text)
        #expect(model.inbox.drafts.reply("a") == "ok")
        await Self.type(monitor, window, "j")
        #expect(await InboxKeyboardTests.until { editor.string == "okj" })
        #expect(model.inbox.open?.id == "a")
    }

    // MARK: Wide pane layout

    @Test func theReplyBoxSharesTheMessageColumn() async throws {
        let id = "wide-reader"
        let plugin = IndexInboxPlugin([
            InboxNavigationTests.conversation(id, "waiting_on_you", "12:00", card: true),
        ])
        let model = await InboxNavigationTests.model(plugin)
        await model.inbox.select(id, client: model.inboxClient())
        let (window, view) = Self.showWideInbox(model)
        defer { Self.closeWideInbox(window) }

        let message: InboxColumnProbe.Target = .message(id + "-m-3")
        try #require(await InboxKeyboardTests.until {
            view.layoutSubtreeIfNeeded()
            return InboxColumnProbe.frames[message] != nil && InboxColumnProbe.frames[.replyBox] != nil
        })
        let row = try #require(InboxColumnProbe.frames[message])
        let reply = try #require(InboxColumnProbe.frames[.replyBox])
        #expect(abs(row.minX - reply.minX) < 1)
        #expect(abs(row.width - reply.width) < 1)
        Self.expectCentredColumn(reply, paneWidth: view.bounds.width)
    }

    @Test func inboxTextAndReplyBoxAlignWithTheSession() async throws {
        let id = "wide-alignment"
        let plugin = IndexInboxPlugin([
            InboxNavigationTests.conversation(id, "waiting_on_you", "12:00", card: true),
        ])
        let model = await InboxNavigationTests.model(plugin)
        await model.inbox.select(id, client: model.inboxClient())
        let (inboxWindow, inboxView) = Self.showWideInbox(model)
        defer { Self.closeWideInbox(inboxWindow) }

        let host = HostStore(offer: .direct(serverId: "alignment-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "Fixture", clientId: "test", appVersion: "test")
        let agent = try #require(Agent(["id": "alignment-session", "status": "idle", "title": "Fixture", "cwd": "/test"]))
        host.agents[agent.id] = agent
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "fixture", "entries": [
            ["seqStart": 0, "seqEnd": 0, "item": ["type": "assistant_message", "text": "A plain session reply."]],
        ], "startCursor": ["seq": 0], "endCursor": ["seq": 0]])
        host.timelines[agent.id] = timeline
        let sessionModel = AppModel(testHosts: [host])
        sessionModel.destination = .agent(AgentRef(serverId: host.id, agentId: agent.id))
        let (sessionWindow, sessionView) = Self.showWidePane(
            AgentView(host: host, agentId: agent.id, workspace: nil).environment(sessionModel))
        defer {
            sessionWindow.contentView = nil
            sessionWindow.close()
        }

        let incoming: InboxColumnProbe.Target = .messageText(id + "-m-1")
        let card: InboxColumnProbe.Target = .messageText(id + "-m-3")
        try #require(await InboxKeyboardTests.until {
            inboxView.layoutSubtreeIfNeeded()
            sessionView.layoutSubtreeIfNeeded()
            return [incoming, card, .replyBox].allSatisfy { InboxColumnProbe.frames[$0] != nil }
                && InboxKeyboardTests.find(ReplyNativeTextView.self, in: sessionView)?.string == "A plain session reply."
                && InboxKeyboardTests.find(MacComposerEditor.self, in: sessionView)?.enclosingScrollView != nil
        })
        let sessionText = try #require(InboxKeyboardTests.find(ReplyNativeTextView.self, in: sessionView))
        let sessionTextX = sessionText.convert(sessionText.textContainerOrigin, to: sessionView).x
        for target in [incoming, card] {
            let inboxText = try #require(InboxColumnProbe.frames[target])
            #expect(abs(inboxText.minX - sessionTextX) < 1)
        }

        let editor = try #require(InboxKeyboardTests.find(MacComposerEditor.self, in: sessionView))
        let scroll = try #require(editor.enclosingScrollView)
        // ComposerShell pads its editor by 6 points, then its glass box by another 8.
        let composer = scroll.convert(scroll.bounds, to: sessionView).insetBy(dx: -14, dy: 0)
        let reply = try #require(InboxColumnProbe.frames[.replyBox])
        #expect(abs(reply.minX - composer.minX) < 1)
        #expect(abs(reply.width - composer.width) < 1)
    }

    @Test func bothIndexGroupsShareTheCentredColumn() async throws {
        let plugin = IndexInboxPlugin([
            InboxNavigationTests.conversation("wide-waiting", "waiting_on_you", "12:00"),
            InboxNavigationTests.conversation("wide-john", "waiting_on_you", "13:00", to: InboxRecordTests.coFounderRecipient),
        ])
        let model = await InboxNavigationTests.model(plugin)
        let (window, view) = Self.showWideInbox(model)
        defer { Self.closeWideInbox(window) }

        let rows: [InboxColumnProbe.Target] = [.indexRow("c:wide-waiting"), .indexRow("c:wide-john")]
        try #require(await InboxKeyboardTests.until {
            view.layoutSubtreeIfNeeded()
            return rows.allSatisfy { InboxColumnProbe.frames[$0] != nil }
        })
        for row in rows {
            Self.expectCentredColumn(try #require(InboxColumnProbe.frames[row]), paneWidth: view.bounds.width)
        }
    }

    private static func showWideInbox(_ model: AppModel) -> (NSWindow, NSView) {
        InboxColumnProbe.recording = true
        return showWidePane(InboxView(model: model).environment(model))
    }

    private static func showWidePane(_ root: some View) -> (NSWindow, NSView) {
        let bounds = NSRect(x: 0, y: 0, width: 1800, height: 700)
        let window = offscreenWindow(contentRect: bounds, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: root.frame(width: bounds.width, height: bounds.height))
        view.sizingOptions = []
        window.contentView = view
        view.frame = bounds
        return (window, view)
    }

    private static func closeWideInbox(_ window: NSWindow) {
        window.contentView = nil
        window.close()
        InboxColumnProbe.recording = false
        InboxColumnProbe.frames.removeAll()
    }

    private static func expectCentredColumn(_ frame: CGRect, paneWidth: CGFloat) {
        #expect(abs(frame.midX - paneWidth / 2) < 1)
        #expect(abs(frame.width - min(Theme.chatMaxWidth, paneWidth - 32)) < 1)
    }

    // MARK: Renders for the owner to look at

    /// The index and the reader drawn to PNG files in the temporary directory, for a person to look at; the test
    /// checks only that each was drawn.
    @Test func rendersTheIndexAndTheReader() async throws {
        let plugin = IndexInboxPlugin([
            InboxNavigationTests.conversation("b", "waiting_on_you", "12:00", card: true,
                                              subject: "Skip week: what happens to the missed sessions?", snippet: "An athlete skips a whole week"),
            InboxNavigationTests.conversation("a", "waiting_on_you", "10:00", subject: "Release 1.8 is ready to land",
                                              snippet: "The suite passed twice"),
            InboxNavigationTests.conversation("d", "waiting_on_you", "13:00", subject: "Lift preview fix", snippet: "Working on it",
                                              to: InboxRecordTests.coFounderRecipient),
            InboxNavigationTests.conversation("c", "waiting_on_you", "11:00", card: true, subject: "Plan check for the sidebar",
                                              to: InboxRecordTests.coFounderRecipient),
        ])
        let (model, monitor, window, view) = await Self.inbox(plugin)
        defer { window.contentView = nil }
        #expect(await InboxKeyboardTests.until { model.inboxGroups.index.ids.count == 4 })
        await Self.press(monitor, window, "j", keyCode: 38)
        await Self.press(monitor, window, "j", keyCode: 38)
        try Self.savePNG(view, "paseo-inboxnav-index.png")

        await Self.press(monitor, window, "k", keyCode: 40)
        await Self.press(monitor, window, "o", keyCode: 31)
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "b" })
        await InboxKeyboardTests.settle()
        try Self.savePNG(view, "paseo-inboxnav-reader.png")
    }

    static func savePNG(_ view: NSView, _ name: String) throws {
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let path = URL(fileURLWithPath: "/tmp").appendingPathComponent(name)
        try png.write(to: path)
        print("INBOXNAV render=\(path.path)")
        #expect(png.count > 10_000)
    }
}
#endif
