import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// A plugin whose conversations change as he works: `list` and `get` read them by id, `close` closes one, `answer`
/// records his option, `send` adds his reply (or fails while `failingSends` is set), and a seat's message reopens
/// a closed conversation, as the plugin's state rule does.
actor IndexInboxPlugin: InboxTransport {
    struct Conversation {
        var id: String
        var kind = "mail"
        var subject: String
        var seat = "Engine"
        var state: String
        var updated: String
        var snippet = ""
        var messages: [JSONValue] = []
        var to: String?
    }

    private var conversations: [String: Conversation] = [:]
    private(set) var calls: [FakeInboxPlugin.Call] = []
    private var failingSends = false

    func setFailingSends(_ value: Bool) { failingSends = value }

    init(_ rows: [Conversation]) {
        for row in rows { conversations[row.id] = row }
    }

    /// A seat writes to `id`: its message lands and the conversation waits on him again, closed or not.
    func seatWrites(_ id: String, text: String, at: String) {
        guard var c = conversations[id] else { return }
        c.messages.append(.object(["id": .string(id + "-m-\(c.messages.count + 1)"), "from": .string(c.seat), "at": .string(at),
                                   "text": .string(text)]))
        c.state = "waiting_on_you"
        c.updated = at
        conversations[id] = c
    }

    func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue {
        calls.append(FakeInboxPlugin.Call(method: method, input: input))
        let id = input["id"]?.stringValue ?? ""
        switch method {
        case "list":
            // The plugin's own order: newest first.
            let rows = conversations.values.sorted { $0.updated > $1.updated }
            return .object(["conversations": .array(rows.map { Self.json($0, messages: false) }),
                            "seats": [["name": "Engine", "agentId": "engine"]]])
        case "get":
            guard let c = conversations[id] else { throw HostStore.ActionError.rejected("no conversation") }
            return Self.json(c, messages: true)
        case "close":
            guard var c = conversations[id] else { throw HostStore.ActionError.rejected("no conversation") }
            c.state = "closed"
            conversations[id] = c
            return Self.json(c, messages: true)
        case "answer":
            guard var c = conversations[id], let option = input["option"] else { throw HostStore.ActionError.rejected("no conversation") }
            c.messages.append(.object(["id": .string(id + "-answer"), "from": "ryaan", "text": "", "answer": option]))
            // The plugin closes a card with its answer.
            c.state = c.kind == "card" ? "closed" : "waiting_on_seat"
            conversations[id] = c
            return Self.json(c, messages: true)
        case "send":
            if failingSends { throw HostStore.ActionError.rejected("send failed") }
            guard var c = conversations[id], let text = input["text"] else { throw HostStore.ActionError.rejected("no conversation") }
            c.messages.append(.object(["id": .string(id + "-m-\(c.messages.count + 1)"), "from": "ryaan", "text": text]))
            c.state = "waiting_on_seat"
            conversations[id] = c
            return Self.json(c, messages: true)
        default:
            throw HostStore.ActionError.rejected("no method " + method)
        }
    }

    static func json(_ c: Conversation, messages: Bool) -> JSONValue {
        var raw: [String: JSONValue] = ["id": .string(c.id), "kind": .string(c.kind), "subject": .string(c.subject),
                                        "seat": .string(c.seat), "state": .string(c.state), "updatedAt": .string(c.updated),
                                        "snippet": .string(c.snippet)]
        if messages { raw["messages"] = .array(c.messages) }
        raw["to"] = c.to.map(JSONValue.string)
        return .object(raw)
    }
}

/// The Mac inbox's index and reader: the index's order and marks, and every key of each, carried out on the store
/// with a fake plugin. The keys go through the key table, as the window's monitor sends them.
@MainActor @Suite(.serialized) struct InboxNavigationTests {
    static func key(_ characters: String, code: UInt16 = 0, shift: Bool = false, control: Bool = false) -> NavKeyPress {
        NavKeyPress(characters: characters, keyCode: code, control: control, shift: shift)
    }

    static let enter = key("\r", code: NavKeyPress.returnKeyCode)
    static let space = key(" ", code: NavKeyPress.spaceKeyCode)
    static let shiftSpace = key(" ", code: NavKeyPress.spaceKeyCode, shift: true)

    /// Three messages, the last a card question when `card` is set.
    static func messages(_ id: String, card: Bool = false) -> [JSONValue] {
        var rows: [JSONValue] = (1...2).map { i in
            .object(["id": .string(id + "-m-\(i)"), "from": .string(i == 2 ? "ryaan" : "Engine"), "text": .string("Message \(i) of " + id)])
        }
        var last: [String: JSONValue] = ["id": .string(id + "-m-3"), "from": "Engine", "text": .string("Message 3 of " + id)]
        if card {
            last["options"] = [["n": 1, "text": "Drop them"],
                               ["n": 2, "text": "Carry them", "note": "Adds a week.", "files": ["/schedule.md"]]]
            last["files"] = ["/calendar.md"]
        }
        rows.append(.object(last))
        return rows
    }

    static func conversation(_ id: String, _ state: String, _ updated: String, card: Bool = false,
                             subject: String? = nil, snippet: String = "", to: String? = nil) -> IndexInboxPlugin.Conversation {
        IndexInboxPlugin.Conversation(id: id, kind: card ? "card" : "mail", subject: subject ?? "Subject " + id, state: state,
                                      updated: "2026-12-05T" + updated + ":00Z", snippet: snippet, messages: messages(id, card: card),
                                      to: to)
    }

    /// Waiting on him: b (a card, newest) then a. With John: d then c. Archive: x.
    static func plugin() -> IndexInboxPlugin {
        IndexInboxPlugin([
            conversation("a", "waiting_on_you", "10:00"),
            conversation("b", "waiting_on_you", "12:00", card: true),
            conversation("c", "waiting_on_you", "11:00", to: InboxRecordTests.coFounderRecipient),
            conversation("d", "waiting_on_you", "13:00", to: InboxRecordTests.coFounderRecipient),
            conversation("x", "closed", "14:00"),
        ])
    }

    /// A model showing the inbox's index, read from `plugin`.
    static func model(_ plugin: any InboxTransport) async -> AppModel {
        let model = AppModel(testHosts: [])
        model.inboxClientForTests = InboxClient(transport: plugin)
        await model.inbox.refresh(target: "winbox", client: model.inboxClient())
        model.destination = .inbox
        model.keyboard.pane = .main
        model.inboxGroups = model.makeInboxGroups()
        return model
    }

    /// One key in nav mode: the key table's action, carried out. Fails the test when the table leaves the key.
    static func press(_ model: AppModel, _ key: NavKeyPress, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let action = NavKeys.action(key, mode: .nav, pane: model.keyboard.pane, main: model.navMainPage) else {
            Issue.record("\(key.characters) does nothing on \(model.navMainPage)", sourceLocation: sourceLocation)
            return
        }
        model.performNav(action)
    }

    static func press(_ model: AppModel, _ characters: String, sourceLocation: SourceLocation = #_sourceLocation) {
        press(model, key(characters, shift: characters != characters.lowercased()), sourceLocation: sourceLocation)
    }

    /// Opens `id` with Enter from the index and waits for its messages.
    static func open(_ model: AppModel, _ id: String) async {
        model.keyboard.inboxRow = "c:" + id
        press(model, enter)
        _ = await InboxKeyboardTests.until { model.inbox.open?.id == id }
    }

    static func notifications(_ name: Notification.Name) -> (count: () -> Int, stop: () -> Void) {
        final class Counter: @unchecked Sendable { var n = 0 }
        let counter = Counter()
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in counter.n += 1 }
        return ({ counter.n }, { NotificationCenter.default.removeObserver(token) })
    }

    // MARK: The index's order and marks

    @Test func theIndexListsWhatWaitsOnHimNewestFirstThenWithJohn() async {
        let model = await Self.model(Self.plugin())
        let index = model.inboxGroups.index
        #expect(index.waiting.map(\.id) == ["c:b", "c:a"])
        #expect(index.withCoFounder.map(\.id) == ["c:d", "c:c"])
        #expect(index.ids == ["c:b", "c:a", "c:d", "c:c"])
        // Marks: waiting on him on b and a, a card on b alone; none on what is John's.
        #expect(index.rows.map(\.waitingOnYou) == [true, true, false, false])
        #expect(index.rows.map(\.card) == [true, false, false, false])

        // Archive: the closed conversations alone.
        model.inbox.showDone = true
        #expect(model.makeInboxGroups().index.ids == ["c:x"])
        #expect(model.makeInboxGroups().index.withCoFounder.isEmpty)
    }

    @Test func sessionsWaitingOnHimFollowHisConversations() throws {
        var groups = InboxGroups()
        groups.waitingOnYou = [InboxModelTests.conversation("w", "waiting_on_you")]
        groups.withCoFounder = [InboxModelTests.conversation("h", "waiting_on_you")]
        let ref = AgentRef(serverId: "h", agentId: "q")
        groups.prompts = [InboxPrompt(ref: ref, sessionTitle: "Worker", hostLabel: "winbox", request: "Bash", count: 1)]
        let index = InboxIndex.make(groups, done: false, filter: "")
        #expect(index.waiting.map(\.id) == ["c:w", "p:h|q"])
        #expect(index.withCoFounder.map(\.id) == ["c:h"])
        #expect(index.waiting[1].waitingOnYou)
        // j and k in the reader walk only the conversations.
        #expect(index.conversationIds == ["w", "h"])
    }

    @Test func newestActivityFirstWithThePluginsOrderForTiesAndNoTimeLast() {
        let a = InboxModelTests.conversation("a", "waiting_on_you", updated: "2026-12-05T10:00:00Z")
        let b = InboxModelTests.conversation("b", "waiting_on_you", updated: "2026-12-05T12:00:00Z")
        let c = InboxModelTests.conversation("c", "waiting_on_you", updated: "2026-12-05T10:00:00Z")
        let none = InboxConversation(.object(["id": "n", "state": "waiting_on_you"]))!
        #expect(InboxIndex.newestFirst([none, a, b, c]).map(\.id) == ["b", "a", "c", "n"])
    }

    @Test func theFilterKeepsRowsHoldingEveryWordInAnyCase() async {
        let plugin = IndexInboxPlugin([
            Self.conversation("a", "waiting_on_you", "10:00", subject: "Skip week", snippet: "missed sessions"),
            Self.conversation("b", "waiting_on_you", "11:00", subject: "Release notes"),
        ])
        let model = await Self.model(plugin)
        model.inbox.filter = "skip"
        #expect(model.makeInboxGroups().index.ids == ["c:a"])
        model.inbox.filter = "ENGINE missed"
        #expect(model.makeInboxGroups().index.ids == ["c:a"])
        model.inbox.filter = "engine"
        #expect(model.makeInboxGroups().index.ids == ["c:b", "c:a"])
        model.inbox.filter = "nothing like it"
        #expect(model.makeInboxGroups().index.ids.isEmpty)
    }

    @Test func searchLabelsEachConversationFromEitherListEvenWithNoResponseSelected() {
        let inbox = InboxModelTests.conversation("inbox", "waiting_on_you")
        let kept = InboxModelTests.conversation("kept", "waiting_on_seat")
        let archived = InboxModelTests.conversation("archived", "closed")
        let waiting = InboxModelTests.conversation("waiting", "waiting_on_seat")
        let groups = InboxGroups.make(conversations: [inbox, kept, archived, waiting], prompts: [], kept: [kept.id])

        for done in [false, true] {
            let results = InboxIndex.make(groups, done: done, archiveFilter: .noResponse, filter: inbox.seat)
            #expect(results.conversationIds == [inbox.id, kept.id, archived.id, waiting.id])
            #expect(results.rows.map(\.searchLocation) == [.inbox, .inbox, .archive, .archive])
        }
        let unfiltered = InboxIndex.make(groups, done: true, archiveFilter: .noResponse, filter: "")
        #expect(unfiltered.conversationIds == [waiting.id])
        #expect(unfiltered.rows.first?.searchLocation == nil)
    }

    // MARK: Index keys

    @Test func exclusiveCardsFollowTheOwnersSectionsAndFilterAndArchiveNormally() async {
        let recipient = InboxRecordTests.coFounderRecipient
        let plugin = IndexInboxPlugin([
            Self.conversation("archived", "closed", "15:00", card: true, to: recipient),
            Self.conversation("exclusive-new", "waiting_on_you", "14:00", card: true, subject: "Delivery plan", to: recipient),
            Self.conversation("exclusive-old", "waiting_on_seat", "13:00", card: true, to: recipient),
            Self.conversation("shared", "waiting_on_you", "12:00", card: true, to: "both"),
            Self.conversation("seat", "waiting_on_seat", "11:00"),
        ])
        let model = await Self.model(plugin)
        let index = model.inboxGroups.index
        // What waits on a seat, John's card among it, is in Archive.
        #expect(index.waiting.map(\.id) == ["c:shared"])
        #expect(index.withCoFounder.map(\.id) == ["c:exclusive-new"])
        #expect(index.withCoFounder.allSatisfy { $0.card && !$0.waitingOnYou })
        #expect(index.ids == ["c:shared", "c:exclusive-new"])
        #expect(index.conversationIds == ["shared", "exclusive-new"])

        model.inbox.filter = "delivery"
        let filtered = model.makeInboxGroups().index
        #expect(filtered.ids == ["c:exclusive-new"])
        #expect(!filtered.isEmpty)

        model.inbox.filter = ""
        model.inbox.showDone = true
        let archive = model.makeInboxGroups().index
        #expect(archive.ids == ["c:archived", "c:exclusive-old", "c:seat"])
        #expect(archive.withCoFounder.isEmpty)
    }

    @Test func jAndKMoveGAndGJumpEnterAndOOpen() async {
        let model = await Self.model(Self.plugin())
        #expect(model.navMainPage == .inbox)
        Self.press(model, "j")
        #expect(model.keyboard.inboxRow == "c:b")
        Self.press(model, "j")
        Self.press(model, "j")
        #expect(model.keyboard.inboxRow == "c:d")
        Self.press(model, "k")
        #expect(model.keyboard.inboxRow == "c:a")
        Self.press(model, "G")
        #expect(model.keyboard.inboxRow == "c:c")
        // g g: the first g reaches the top and the second stays there.
        Self.press(model, "g")
        #expect(model.keyboard.inboxRow == "c:b")
        Self.press(model, "g")
        #expect(model.keyboard.inboxRow == "c:b")

        // Enter opens the highlighted conversation in the reader.
        Self.press(model, "j")
        Self.press(model, Self.enter)
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "a" })
        #expect(model.navMainPage == .inboxReader)

        // o does the same, from the index again.
        Self.press(model, "u")
        #expect(model.navMainPage == .inbox)
        Self.press(model, "j")
        Self.press(model, "o")
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "d" })
    }

    @Test func slashGoesToTheFilterAndDSwitchesToArchiveAndBack() async {
        let model = await Self.model(Self.plugin())
        let filter = Self.notifications(.focusInboxFilter)
        defer { filter.stop() }
        Self.press(model, "/")
        #expect(filter.count() == 1)

        Self.press(model, "d")
        #expect(model.inbox.showDone)
        model.inboxGroups = model.makeInboxGroups()
        Self.press(model, "j")
        #expect(model.keyboard.inboxRow == "c:x")
        Self.press(model, "d")
        #expect(!model.inbox.showDone)
        model.inboxGroups = model.makeInboxGroups()
        #expect(model.navInboxRows == ["c:b", "c:a", "c:d", "c:c"])
    }

    // MARK: Reader keys

    /// The index's and the reader's keys, as the key table gives them with the main pane holding the keys.
    @Test func theIndexAndReaderKeyTable() {
        func action(_ key: NavKeyPress, _ main: NavMainPage, pane: NavPane = .main) -> NavAction? {
            NavKeys.action(key, mode: .nav, pane: pane, main: main)
        }
        let down = Self.key("\u{F701}", code: NavKeyPress.downKeyCode)
        let up = Self.key("\u{F700}", code: NavKeyPress.upKeyCode)

        // The reader: j and k the next and previous conversation, the arrows a few lines, u and i the index.
        #expect(action(Self.key("j"), .inboxReader) == .nextConversation(1))
        #expect(action(Self.key("k"), .inboxReader) == .nextConversation(-1))
        #expect(action(down, .inboxReader) == .scroll(.points(NavKeys.lineStep)))
        #expect(action(up, .inboxReader) == .scroll(.points(-NavKeys.lineStep)))
        #expect(action(Self.key("u"), .inboxReader) == .backToIndex)
        #expect(action(Self.key("i"), .inboxReader) == .openInbox)
        #expect(action(Self.key("a"), .inboxReader) == .openArchive)
        #expect(action(Self.key("n"), .inboxReader) == nil)
        #expect(action(Self.key("p"), .inboxReader) == nil)
        for n in 1...9 { #expect(action(Self.key("\(n)"), .inboxReader) == .answer(n)) }
        #expect(action(Self.key("e"), .inboxReader) == .archive)
        #expect(action(Self.key("r"), .inboxReader) == .reply)
        #expect(action(Self.space, .inboxReader) == .scroll(.pages(NavKeys.readerPage)))
        #expect(action(Self.key("d", control: true), .inboxReader) == .scroll(.pages(0.5)))
        #expect(action(Self.key("g"), .inboxReader) == .first)
        #expect(action(Self.key("G", shift: true), .inboxReader) == .last)

        // The index: j, k and the arrows move the highlight; i stays on it; n, p, u, e, r and numbers are not keys.
        #expect(action(Self.key("j"), .inbox) == .move(1))
        #expect(action(Self.key("k"), .inbox) == .move(-1))
        #expect(action(down, .inbox) == .move(1))
        #expect(action(up, .inbox) == .move(-1))
        #expect(action(Self.key("i"), .inbox) == .openInbox)
        #expect(action(Self.key("a"), .inbox) == .openArchive)
        #expect(action(Self.key("d"), .inbox) == .toggleDone)
        for key in ["n", "p", "u", "e", "r", "1", "9"] { #expect(action(Self.key(key), .inbox) == nil, "\(key)") }

        // i and a from every other page.
        for page in [NavMainPage.timeline, .seats, .other] {
            #expect(action(Self.key("i"), page) == .openInbox)
            #expect(action(Self.key("a"), page) == .openArchive)
        }
    }

    @Test func arrowsScrollTheReaderAndGAndGGoToItsEnds() async {
        let model = await Self.model(Self.plugin())
        let scrolls = TimelineKeyScrolls()
        model.keyboard.showReader(scrolls)
        defer { model.keyboard.hideReader(scrolls) }
        await Self.open(model, "a")
        Self.press(model, Self.key("\u{F701}", code: NavKeyPress.downKeyCode))
        #expect(scrolls.serial == 1)
        #expect(scrolls.move == .points(NavKeys.lineStep))
        Self.press(model, Self.key("\u{F700}", code: NavKeyPress.upKeyCode))
        #expect(scrolls.move == .points(-NavKeys.lineStep))
        Self.press(model, "g")
        #expect(scrolls.move == .top)
        Self.press(model, "G")
        #expect(scrolls.serial == 4)
        #expect(scrolls.move == .points(.greatestFiniteMagnitude))
        // None of these leaves the conversation.
        #expect(model.inbox.selection == .conversation("a"))
    }

    @Test func jAndKOpenTheNextAndPreviousConversationInTheIndexsOrderAndUReturns() async {
        let plugin = Self.plugin()
        let model = await Self.model(plugin)
        await Self.open(model, "b")
        Self.press(model, "j")
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "a" })
        #expect(model.navMainPage == .inboxReader)
        Self.press(model, "j")
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "d" })
        Self.press(model, "k")
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "a" })

        // A seat's reply brings x back from Archive to the top; j keeps the order the index had when the reader opened.
        await plugin.seatWrites("x", text: "Later", at: "2026-12-05T15:00:00Z")
        await model.inbox.refresh(target: "winbox", client: model.inboxClient())
        model.inboxGroups = model.makeInboxGroups()
        #expect(model.navInboxRows.first == "c:x")
        Self.press(model, "j")
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "d" })
        Self.press(model, "j")
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "c" })
        // At the end j stays.
        Self.press(model, "j")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(model.inbox.open?.id == "c")
        #expect(model.inbox.selection == .conversation("c"))

        // u: back to the index, with the conversation highlighted.
        Self.press(model, "u")
        #expect(model.inbox.selection == nil)
        #expect(model.navMainPage == .inbox)
        #expect(model.keyboard.inboxRow == "c:c")
        #expect(model.keyboard.highlighted(.inbox, page: model.navMainPage) == "c:c")
    }

    @Test func iShowsTheIndexFromTheReaderAndFromAnotherPage() async {
        let model = await Self.model(Self.plugin())
        await Self.open(model, "d")

        // From the reader: the index, with the conversation highlighted.
        Self.press(model, "i")
        #expect(model.inbox.selection == nil)
        #expect(model.navMainPage == .inbox)
        #expect(model.keyboard.inboxRow == "c:d")

        // In the index, i keeps the highlight where it is.
        Self.press(model, "j")
        Self.press(model, "i")
        #expect(model.keyboard.inboxRow == "c:c")

        // From another page while a conversation was open: the index again, not the conversation. (Opening the
        // Inbox from another page polls it, which in this model with no hosts clears it afterwards, so this comes
        // last.)
        await Self.open(model, "a")
        model.destination = .seats
        Self.press(model, "i")
        #expect(model.destination == .inbox)
        #expect(model.inbox.selection == nil)
        #expect(model.keyboard.inboxRow == "c:a")
    }

    @Test func iShowsTheInboxListAndAShowsArchiveWhicheverListWasShowing() async {
        let model = await Self.model(Self.plugin())

        // From the Archive index: i shows the Inbox list, with no highlight carried over from Archive.
        Self.press(model, "d")
        model.inboxGroups = model.makeInboxGroups()
        Self.press(model, "j")
        #expect(model.keyboard.inboxRow == "c:x")
        Self.press(model, "i")
        #expect(!model.inbox.showDone)
        #expect(model.navMainPage == .inbox)
        #expect(model.keyboard.inboxRow == nil)
        model.inboxGroups = model.makeInboxGroups()
        #expect(model.navInboxRows == ["c:b", "c:a", "c:d", "c:c"])

        // From the Inbox index: i stays on the Inbox with its highlight; a shows Archive, d still switches back.
        Self.press(model, "j")
        Self.press(model, "i")
        #expect(!model.inbox.showDone)
        #expect(model.keyboard.inboxRow == "c:b")
        Self.press(model, "a")
        #expect(model.inbox.showDone)
        #expect(model.keyboard.inboxRow == nil)
        Self.press(model, "a")
        #expect(model.inbox.showDone)
        Self.press(model, "d")
        #expect(!model.inbox.showDone)

        // From a conversation opened from Archive: i shows the Inbox list, a the Archive list with it highlighted.
        Self.press(model, "a")
        model.inboxGroups = model.makeInboxGroups()
        model.inbox.archiveFilter = .all
        model.inboxGroups = model.makeInboxGroups()
        await Self.open(model, "x")
        Self.press(model, "i")
        #expect(model.inbox.selection == nil)
        #expect(!model.inbox.showDone)
        #expect(model.keyboard.inboxRow == nil)
        model.inboxGroups = model.makeInboxGroups()
        Self.press(model, "a")
        model.inboxGroups = model.makeInboxGroups()
        await Self.open(model, "x")
        Self.press(model, "a")
        #expect(model.inbox.selection == nil)
        #expect(model.inbox.showDone)
        #expect(model.keyboard.inboxRow == "c:x")

        // From a conversation opened from the Inbox: a shows Archive without it; i shows the Inbox with it.
        Self.press(model, "i")
        model.inboxGroups = model.makeInboxGroups()
        await Self.open(model, "a")
        Self.press(model, "a")
        #expect(model.inbox.selection == nil)
        #expect(model.inbox.showDone)
        #expect(model.keyboard.inboxRow == nil)
        Self.press(model, "i")
        model.inboxGroups = model.makeInboxGroups()
        await Self.open(model, "a")
        Self.press(model, "i")
        #expect(model.inbox.selection == nil)
        #expect(!model.inbox.showDone)
        #expect(model.keyboard.inboxRow == "c:a")

        // Archive's filter is as he left it.
        #expect(model.inbox.archiveFilter == .all)
    }

    @Test func aFromAnotherPageShowsTheArchiveList() async {
        let model = await Self.model(Self.plugin())
        model.inbox.archiveFilter = .noResponse
        model.destination = .seats
        Self.press(model, "a")
        #expect(model.destination == .inbox)
        #expect(model.inbox.showDone)
        #expect(model.inbox.archiveFilter == .noResponse)
    }

    @Test func jInAConversationOpenedFromElsewhereWalksTheIndexAsItIs() async {
        let model = await Self.model(Self.plugin())
        // The Seats page selects a conversation without giving the reader the index's order.
        model.keyboard.readerOrder = []
        await model.inbox.select("a", client: model.inboxClient())
        #expect(model.navMainPage == .inboxReader)
        Self.press(model, "j")
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "d" })
    }

    @Test func rPutsTheKeyboardInTheReplyBoxOnlyInTheReader() async {
        let model = await Self.model(Self.plugin())
        #expect(NavKeys.action(Self.key("r"), mode: .nav, pane: .main, main: model.navMainPage) == nil)
        let reply = Self.notifications(.focusInboxReply)
        defer { reply.stop() }
        await Self.open(model, "a")
        Self.press(model, "r")
        #expect(reply.count() == 1)
    }

    @Test func aNumberAnswersTheOpenCardAtOnce() async {
        let plugin = Self.plugin()
        let model = await Self.model(plugin)
        model.inbox.drafts.setReply("", for: "b")
        await Self.open(model, "b")
        #expect(model.inbox.openQuestion?.id == "b-m-3")
        let before = await plugin.calls.count

        // 2: the answer goes to the plugin with nothing asked first, which closes the card, and the index shows
        // with the next conversation, a, highlighted.
        Self.press(model, "2")
        #expect(await InboxKeyboardTests.until { model.inbox.selection == nil })
        let calls = await plugin.calls.dropFirst(before)
        #expect(calls.map(\.method) == ["answer"])
        #expect(calls.first?.input["id"] == "b")
        #expect(calls.first?.input["option"] == .number(2))
        #expect(model.inbox.sends == 1)
        #expect(model.navMainPage == .inbox)
        #expect(await InboxKeyboardTests.until { model.keyboard.inboxRow == "c:a" })

        // With no question open, a number sends nothing.
        await Self.open(model, "a")
        let opened = await plugin.calls.count
        Self.press(model, "1")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await plugin.calls.count == opened)
        // In the index a number is not a key.
        #expect(NavKeys.action(Self.key("1"), mode: .nav, pane: .main, main: .inbox) == nil)
    }

    @Test func eArchivesReturnsToTheIndexAndHighlightsTheNextConversation() async {
        let plugin = Self.plugin()
        let model = await Self.model(plugin)
        await Self.open(model, "a")
        Self.press(model, "e")
        #expect(await InboxKeyboardTests.until { model.inbox.selection == nil })
        #expect(await plugin.calls.contains { $0.method == "close" && $0.input["id"] == "a" })
        #expect(model.navMainPage == .inbox)
        // a was second of b, a, d, c: d takes its place.
        #expect(model.keyboard.inboxRow == "c:d")
        model.inboxGroups = model.makeInboxGroups()
        #expect(model.navInboxRows == ["c:b", "c:d", "c:c"])

        // The last conversation highlights the one before it.
        await Self.open(model, "c")
        Self.press(model, "e")
        #expect(await InboxKeyboardTests.until { model.inbox.selection == nil })
        #expect(model.keyboard.inboxRow == "c:d")
    }

    @Test func spaceAndShiftSpacePageTheReaderAndCtrlKeysPageItToo() async {
        let model = await Self.model(Self.plugin())
        let scrolls = TimelineKeyScrolls()
        model.keyboard.showReader(scrolls)
        defer { model.keyboard.hideReader(scrolls) }
        // In the index Space is not a key.
        #expect(NavKeys.action(Self.space, mode: .nav, pane: .main, main: .inbox) == nil)

        await Self.open(model, "a")
        Self.press(model, Self.space)
        #expect(scrolls.serial == 1)
        #expect(scrolls.move == .pages(NavKeys.readerPage))
        Self.press(model, Self.shiftSpace)
        #expect(scrolls.serial == 2)
        #expect(scrolls.move == .pages(-NavKeys.readerPage))
        Self.press(model, Self.key("f", control: true))
        #expect(scrolls.move == .pages(1))
    }

    /// The plugin's state rule: a closed conversation waits on him again when a seat writes to it. The client only
    /// reads the state the list brings.
    @Test func anArchivedConversationComesBackWhenASeatWrites() async throws {
        let open = try JSONValue.parse(#"{"conversations":[{"id":"w-7","kind":"card","subject":"Skip week","seat":"App","state":"waiting_on_you","updatedAt":"2026-12-03T13:40:00Z"}],"seats":[]}"#)
        let closed = try JSONValue.parse(#"{"id":"w-7","kind":"card","subject":"Skip week","seat":"App","state":"closed","updatedAt":"2026-12-03T13:45:00Z"}"#)
        let plugin = FakeInboxPlugin(["list": open, "get": try JSONValue.parse(InboxRecordTests.card), "close": closed])
        let model = await Self.model(plugin)
        #expect(model.navInboxRows == ["c:w-7"])

        // e: the plugin closes it and the index no longer lists it; Done does.
        await Self.open(model, "w-7")
        Self.press(model, "e")
        #expect(await InboxKeyboardTests.until { model.inbox.selection == nil })
        await plugin.set("list", .object(["conversations": [closed], "seats": []]))
        await model.inbox.refresh(target: "winbox", client: model.inboxClient())
        model.inboxGroups = model.makeInboxGroups()
        #expect(model.navInboxRows.isEmpty)
        model.inbox.showDone = true
        #expect(model.makeInboxGroups().index.ids == ["c:w-7"])
        model.inbox.showDone = false

        // The seat writes: the plugin lists it waiting on him again, at the top with its mark.
        let reopened = try JSONValue.parse(#"{"conversations":[{"id":"w-7","kind":"card","subject":"Skip week","seat":"App","state":"waiting_on_you","updatedAt":"2026-12-03T15:00:00Z"},{"id":"w-1","kind":"mail","subject":"s","seat":"App","state":"waiting_on_you","updatedAt":"2026-12-03T14:00:00Z"}],"seats":[]}"#)
        await plugin.set("list", reopened)
        await model.inbox.refresh(target: "winbox", client: model.inboxClient())
        model.inboxGroups = model.makeInboxGroups()
        #expect(model.navInboxRows == ["c:w-7", "c:w-1"])
        #expect(model.inboxGroups.index.waiting.first?.waitingOnYou == true)
        model.inbox.showDone = true
        #expect(model.makeInboxGroups().index.ids.isEmpty)
    }

    // MARK: Panes

    @Test func tabCyclesThePanesShownAndWraps() {
        let all: [NavPane] = [.sidebar, .main, .right]
        #expect(NavKeys.nextPane(from: .sidebar, shown: all, direction: 1) == .main)
        #expect(NavKeys.nextPane(from: .main, shown: all, direction: 1) == .right)
        #expect(NavKeys.nextPane(from: .right, shown: all, direction: 1) == .sidebar)
        #expect(NavKeys.nextPane(from: .sidebar, shown: all, direction: -1) == .right)
        // Without the right pane, Tab goes between the sidebar and the main pane.
        #expect(NavKeys.nextPane(from: .main, shown: [.sidebar, .main], direction: 1) == .sidebar)
        // A pane no longer shown counts as the main pane.
        #expect(NavKeys.nextPane(from: .right, shown: [.sidebar, .main], direction: 1) == .sidebar)
        #expect(NavKeys.nextPane(from: .sidebar, shown: [.main], direction: 1) == .main)

        // Tab and Shift+Tab are pane keys in nav mode on every page, and text in a text field.
        for page in [NavMainPage.timeline, .inbox, .inboxReader, .seats, .other] {
            #expect(NavKeys.action(Self.key("\t", code: NavKeyPress.tabKeyCode), mode: .nav, pane: .main, main: page) == .cyclePane(1))
            #expect(NavKeys.action(Self.key("\u{19}", code: NavKeyPress.tabKeyCode, shift: true), mode: .nav, pane: .sidebar,
                                   main: page) == .cyclePane(-1))
            #expect(NavKeys.action(Self.key("\t", code: NavKeyPress.tabKeyCode), mode: .text, pane: .main, main: page) == nil)
        }
    }

    @Test func theReadersKeysWaitForTheMainPane() {
        for key in ["e", "3"] {
            #expect(NavKeys.action(Self.key(key), mode: .nav, pane: .sidebar, main: .inboxReader) == nil, "\(key)")
        }
        #expect(NavKeys.action(Self.space, mode: .nav, pane: .sidebar, main: .inboxReader) == nil)
        // u, i and r reach the reader from either pane; j, k and the arrows move the sidebar while it has the keys.
        #expect(NavKeys.action(Self.key("u"), mode: .nav, pane: .sidebar, main: .inboxReader) == .backToIndex)
        #expect(NavKeys.action(Self.key("i"), mode: .nav, pane: .sidebar, main: .inboxReader) == .openInbox)
        #expect(NavKeys.action(Self.key("j"), mode: .nav, pane: .sidebar, main: .inboxReader) == .move(1))
        #expect(NavKeys.action(Self.key("k"), mode: .nav, pane: .sidebar, main: .inboxReader) == .move(-1))
        #expect(NavKeys.action(Self.key("\u{F701}", code: NavKeyPress.downKeyCode), mode: .nav, pane: .sidebar,
                               main: .inboxReader) == .move(1))
        // The index's keys are not the reader's.
        #expect(NavKeys.action(Self.key("o"), mode: .nav, pane: .main, main: .inboxReader) == nil)
        #expect(NavKeys.action(Self.key("n"), mode: .nav, pane: .main, main: .inbox) == nil)
        #expect(NavKeys.action(Self.key("e"), mode: .nav, pane: .main, main: .inbox) == nil)
        #expect(NavKeys.action(Self.enter, mode: .nav, pane: .main, main: .inboxReader) == nil)
    }
}
