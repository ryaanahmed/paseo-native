#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// Counts the lines TextKit 1 lays out on the main thread anywhere in the process. The typesetter
/// reports each line it lays out to `NSLayoutManager.setLineFragmentRect`; a counting forwarder
/// replaces that method once per process and calls the original.
final class MainThreadLineCounter: @unchecked Sendable {
    static let shared = MainThreadLineCounter()

    private let lock = NSLock()
    private var lines = 0
    private var installed = false

    var count: Int { lock.withLock { lines } }

    private func lineLaidOut() {
        guard Thread.isMainThread else { return }
        lock.withLock { lines += 1 }
    }

    func install() {
        let first = lock.withLock {
            if installed { return false }
            installed = true
            return true
        }
        guard first else { return }

        let selector = #selector(NSLayoutManager.setLineFragmentRect(_:forGlyphRange:usedRect:))
        guard let method = class_getInstanceMethod(NSLayoutManager.self, selector) else { return }
        typealias Original = @convention(c) (NSLayoutManager, Selector, NSRect, NSRange, NSRect) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
        let replacement: @convention(block) (NSLayoutManager, NSRect, NSRange, NSRect) -> Void = { manager, fragment, glyphs, used in
            MainThreadLineCounter.shared.lineLaidOut()
            original(manager, selector, fragment, glyphs, used)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}

/// A streamed reply in a mounted session lays out, per append, the lines the append changed and a
/// constant, however long the reply already is. Before the tail replace, every append laid the
/// whole reply out twice: once in the view and once in a measurement copy.
@Suite(.serialized) @MainActor struct ReplyStreamLayoutTests {
    private static let sentence = String(repeating: "The reader keeps one cursor per file and moves it when a page arrives. ", count: 3)

    /// About `characters` of prose in paragraphs of four sentences, as a reply streams it.
    private static func reply(characters: Int) -> String {
        var text = "Streamed reply."
        var step = 1
        while text.count < characters {
            text += (step.isMultiple(of: 4) ? "\n\n" : " ") + sentence
            step += 1
        }
        return text
    }

    private static func session(reply: String) -> AgentTimeline {
        let entries: [JSONValue] = [
            ["seqStart": 0, "seqEnd": 0, "item": ["type": "user_message", "messageId": "prompt", "text": "Question"]],
            ["seqStart": 1, "seqEnd": 1, "item": ["type": "assistant_message", "text": .string(reply)]],
        ]
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries),
                            "startCursor": ["seq": 0], "endCursor": ["seq": 1]])
        return timeline
    }

    /// The lines of `view`'s layout from the line holding the first character that differs from
    /// `before` to the end: what an append changed.
    private static func changedLines(_ view: ReplyNativeTextView, since before: String) -> Int {
        let old = before as NSString
        let new = view.replyStorage.string as NSString
        var prefix = 0
        let limit = min(old.length, new.length)
        while prefix < limit, old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
        guard let layout = view.layoutManager else { return 0 }
        let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: prefix, length: new.length - prefix),
                                       actualCharacterRange: nil)
        var lines = 0
        layout.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, _, _ in lines += 1 }
        return max(lines, 1)
    }

    /// The height TextKit 1 gives `text` at `width` in a stack of its own.
    private static func referenceHeight(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        let layout = ReplyTextLayout()
        layout.setText(text)
        return layout.size(width: width).height
    }

    @Test func closedTableKeepsItsAttachmentAndDoesNotRelayoutTheReply() async throws {
        MainThreadLineCounter.shared.install()
        let cache = ReplyDocumentCache()
        let markdown = MarkdownRenderCache()
        let content = studyTable(columns: 4, rows: 5) + "\n\n" + Self.reply(characters: 20_000)
        func document(_ text: String) -> ReplyDocument {
            cache.document(markdown.blocks(text), query: "", environment: EnvironmentValues(), markdown: markdown)
        }
        let coordinator = ReplyTextCoordinator()
        let host = ReplyTextHostView(coordinator: coordinator)
        host.frame = CGRect(x: 0, y: 0, width: 700, height: 700)
        let first = document(content)
        host.update(first)
        for _ in 0..<20 where coordinator.view == nil { await Task.yield() }
        let reply = try #require(coordinator.view)
        let index = try #require(first.tables.first?.characterIndex)
        _ = host.replySize(for: 700)
        let last = document(content + " More output.")
        let start = MainThreadLineCounter.shared.count
        host.update(last)
        _ = host.replySize(for: 700)
        let laidOut = MainThreadLineCounter.shared.count - start
        let changed = Self.changedLines(reply, since: first.text.string)
        let attachment = try #require(first.text.attribute(.attachment, at: index, effectiveRange: nil) as? NSTextAttachment)
        #expect(last.text.attribute(.attachment, at: index, effectiveRange: nil) as? NSTextAttachment === attachment)
        #expect(ReplyTextEdit.commonPrefix(first.text, last.text) >= first.text.length - 1)
        #expect(laidOut <= changed + Self.constant)
        print("REPLYSTREAM table=closed laidOut=\(laidOut) changed=\(changed)")
    }

    /// The bound: lines an append changed, plus a constant. Measured 4 December 2026: one line more
    /// than changed per append, at both lengths; before the tail replace, twice the reply's lines
    /// (478 to 502 at 21,500 characters).
    private static let constant = 2

    @Test(arguments: [1_000, 20_000]) func streamedAppendLaysOutOnlyTheChangedLines(characters: Int) async throws {
        MainThreadLineCounter.shared.install()
        try await withFullTimelineDetail {
            let fixture = try TimelineScrollFixture(timeline: Self.session(reply: Self.reply(characters: characters)))
            defer { fixture.close() }
            @MainActor func reply() -> ReplyNativeTextView? {
                fixture.replyViews.first { $0.replyStorage.string.hasPrefix("Streamed reply.") }
            }
            #expect(await fixture.settle { (reply()?.replyStorage.length ?? 0) >= characters && (reply()?.bounds.height ?? 0) > 0 })
            await fixture.pump()

            var seq = 2
            var perAppend: [(lines: Int, changed: Int)] = []
            for step in 0..<6 {
                let view = try #require(reply())
                let before = view.replyStorage.string
                let marker = "Appended \(step)."
                let added = (step.isMultiple(of: 3) ? "\n\n" : " ") + Self.sentence + marker
                let start = MainThreadLineCounter.shared.count
                _ = fixture.host.timelines[fixture.agent.id]?.applyStream(
                    ["epoch": "fixture", "seq": .number(Double(seq)),
                     "event": ["type": "timeline", "item": ["type": "assistant_message", "text": .string(added)]]])
                seq += 1
                #expect(await fixture.settle { reply()?.replyStorage.string.hasSuffix(marker) == true })
                await fixture.pump()
                let lines = MainThreadLineCounter.shared.count - start

                let shown = try #require(reply())
                let changed = Self.changedLines(shown, since: before)
                perAppend.append((lines, changed))
                // The height the lazy stack gives the reply is exact: TextKit's height for its text.
                let width = shown.bounds.width
                #expect(shown.bounds.height == Self.referenceHeight(shown.replyStorage, width: width),
                        "append \(step): view height \(shown.bounds.height) at width \(width)")
            }

            let chars = reply()?.replyStorage.length ?? 0
            let total = reply()?.layoutManager.map { layout in
                var lines = 0
                layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) { _, _, _, _, _ in lines += 1 }
                return lines
            } ?? 0
            print("REPLYSTREAM characters=\(chars) replyLines=\(total) perAppend(lines laid out/changed lines)=\(perAppend.map { "\($0.lines)/\($0.changed)" })")
            for (step, append) in perAppend.enumerated() {
                #expect(append.lines <= append.changed + Self.constant,
                        "append \(step) laid out \(append.lines) lines for \(append.changed) changed lines in a reply of \(total) lines")
            }
        }
    }
}
#endif
