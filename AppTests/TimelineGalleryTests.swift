import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The session view's image gallery, as the lightbox reads it when it opens: the pages of the display
/// items, in their order and with the turns' fold state, as they are at that moment.
@Suite(.serialized) @MainActor struct TimelineGalleryTests {
    /// Turns of a prompt, a fetch whose result holds an image, a reply with an image named for its turn,
    /// and a closing reply. A finished turn folds the fetch into its summary.
    static func entries(turns: Int) -> [JSONValue] {
        var entries: [JSONValue] = []
        func add(_ item: JSONValue) {
            let seq = JSONValue.number(Double(entries.count))
            entries.append(["seqStart": seq, "seqEnd": seq, "item": item])
        }
        for turn in 0..<turns {
            add(["type": "user_message", "messageId": .string("prompt-\(turn)"), "text": .string("Take shot \(turn).")])
            add(["type": "tool_call", "callId": .string("fetch-\(turn)"), "name": "fetch", "status": "completed",
                 "detail": ["type": "fetch", "url": .string("https://example.com/\(turn)"),
                            "result": .string("![Fetched \(turn)](/work/fetched-\(turn).png)")]])
            add(["type": "assistant_message", "text": .string("Here it is.\n\n![Shot \(turn)](/work/shot-\(turn).png)")])
            add(["type": "assistant_message", "text": .string("Turn \(turn) is done.")])
        }
        return entries
    }

    @Test func galleryFollowsTheTimelineAndItsFoldState() async throws {
        let detailKey = "timelineDetail"
        let oldDetail = AppDefaults.store.object(forKey: detailKey)
        AppDefaults.store.set(TimelineDetail.collapseTurns.rawValue, forKey: detailKey)
        defer { AppDefaults.store.set(oldDetail, forKey: detailKey) }

        let entries = Self.entries(turns: 12)
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries),
                            "startCursor": ["seq": 0], "endCursor": ["seq": .number(Double(entries.count - 1))]])
        let fixture = try TimelineScrollFixture(timeline: timeline)
        defer { fixture.close() }
        _ = await fixture.settle(passes: 100) { false }

        let separateReasoning = AppDefaults.store.object(forKey: "autoExpandReasoning") as? Bool ?? true
        func items() -> [DisplayItem] {
            DisplayItem.build(fixture.host.timelines[fixture.agent.id]?.rows ?? [], lastTurnActive: true, collapse: true,
                              separateReasoning: separateReasoning)
        }
        func content(_ expanded: [String: Bool]) -> TimelineGalleryContent {
            TimelineGalleryContent(reader: nil, detail: .collapseTurns, expanded: expanded, sent: [:], received: [:])
        }
        func expected() -> [String] { content(fixture.reading.expanded).pages(in: items()).map(\.title) }
        func shown() -> [String] { fixture.gallery.timelinePages?([:]).map(\.title) ?? [] }

        let folded = shown()
        print("GALLERY folded \(folded)")
        #expect(folded == expected())

        // Expanding a folded turn and its tool group puts the fetched image in the gallery, in its place.
        let summary = try #require(items().first { if case .turnSummary = $0 { true } else { false } })
        guard case .turnSummary(_, _, let hidden) = summary, let tool = hidden.first else {
            Issue.record("a folded turn holds the fetch")
            return
        }
        let toolRow: String? = switch tool {
        case .row(let row, _, _): row.id
        case .group(_, let rows): rows.first?.id
        case .turnSummary: nil
        }
        let toolKey = "tools-" + (try #require(toolRow))
        fixture.reading.expanded[summary.id] = true
        fixture.reading.expanded[toolKey] = true
        await fixture.pump(.milliseconds(100))
        let expanded = shown()
        print("GALLERY expanded \(summary.id) \(toolKey) \(expanded)")
        #expect(expanded == expected())
        #expect(expanded.count > folded.count)

        // A reply with an image arrives while the session follows the bottom.
        _ = fixture.host.timelines[fixture.agent.id]?.applyStream(
            ["epoch": "fixture", "seq": .number(Double(entries.count)),
             "event": ["type": "timeline", "item": ["type": "assistant_message", "text": "One more.\n\n![Shot new](/work/shot-new.png)"]]])
        await fixture.pump(.milliseconds(200))
        let arrived = shown()
        print("GALLERY arrived \(arrived)")
        #expect(arrived == expected())
        #expect(arrived.last == "Shot new")
    }
}
