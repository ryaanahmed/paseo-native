import PaseoKit
import SwiftUI

/// What one session's reply rows computed to draw themselves: parsed Markdown, attributed text and
/// measured sizes, kept by row id and slot so they outlive the row's view. A tool row keeps its
/// preview text in slot 1. A row that the lazy stack
/// let go and mounts again finds its work here. Each entry records the row revision it was last asked
/// for; a new revision rebuilds incrementally from what the entry holds (a streamed reply reparses its
/// open tail), and sizes are kept per document and width.
///
/// Bounded: past `limit` entries, the least recently used quarter is dropped. Replies that arrive are
/// prepared off the main actor (`prepare`), newest first, up to `preparedLimit` at a time.
@MainActor final class TimelineRenderCache {
    struct Key: Hashable {
        let rowID: String
        /// Which Markdown view of the row; a reply has one.
        let slot: Int
    }

    @MainActor final class Entry {
        fileprivate(set) var revision: Int
        fileprivate var lastUse = 0
        let markdown = MarkdownRenderCache()
        /// A tool row's preview text (a diff, input fields or a log), made when a tool row first asks.
        private(set) lazy var toolText = ToolTextCache()
        private var documentCaches: [Int: ReplyDocumentCache] = [:]
        private var sizeCaches: [Int: ReplyTextSizes] = [:]
        fileprivate weak var cache: TimelineRenderCache?

        fileprivate init(revision: Int, cache: TimelineRenderCache) {
            self.revision = revision
            self.cache = cache
        }

        /// The document cache of a text section, by the section's index in the reply.
        func documents(section: Int) -> ReplyDocumentCache {
            if let documents = documentCaches[section] { return documents }
            let documents = ReplyDocumentCache()
            documentCaches[section] = documents
            return documents
        }

        func sizes(section: Int) -> ReplyTextSizes {
            if let sizes = sizeCaches[section] { return sizes }
            let sizes = ReplyTextSizes()
            sizes.cache = cache
            sizeCaches[section] = sizes
            return sizes
        }
    }

    let limit: Int
    let preparedLimit: Int
    /// The width the latest reply was measured at: the reading column, for measuring ahead.
    var replyWidth: CGFloat?
    /// The palette the latest reply was built with, for building ahead in the same appearance.
    var palette: ReplyPalette?
    private var entries: [Key: Entry] = [:]
    private var uses = 0

    init(limit: Int = 1_000, preparedLimit: Int = 200) {
        self.limit = limit
        self.preparedLimit = preparedLimit
    }

    var count: Int { entries.count }

    /// The entry for a row's slot, made when missing. Reading it marks it used.
    func entry(_ key: Key, revision: Int) -> Entry {
        uses += 1
        if let entry = entries[key] {
            entry.lastUse = uses
            if entry.revision != revision { entry.revision = revision }
            return entry
        }
        let entry = Entry(revision: revision, cache: self)
        entry.lastUse = uses
        entries[key] = entry
        if entries.count > limit { evict() }
        return entry
    }

    /// Whether the slot holds work for this revision of its row.
    func holds(_ key: Key, revision: Int) -> Bool { entries[key]?.revision == revision }

    /// Drops the least recently used quarter, so eviction runs once per `limit / 4` new entries.
    private func evict() {
        let keep = limit - limit / 4
        let byUse = entries.sorted { $0.value.lastUse > $1.value.lastUse }
        for (key, _) in byUse.dropFirst(keep) { entries[key] = nil }
    }

    // MARK: Preparing replies that arrive

    /// A row to prepare, as it stands at one revision: a reply, or a sent message, which only needs
    /// its Markdown (its bubble looks for a table).
    struct Pending: Sendable {
        let key: Key
        let revision: Int
        let text: String
        let reply: Bool
    }

    /// The replies and messages to prepare for this revision of the rows, newest first. It walks back from the
    /// end and stops after eight replies in a row that the cache already holds, so a streamed chunk or
    /// an appended row costs a few lookups, not a walk of the session; at most `preparedLimit` rows.
    /// `streaming` is the id of the session's newest row while its reply may still stream: that row is
    /// left to its view, which parses its open tail as it grows. It is named by id, not taken to be the
    /// last of `rows`, because `rows` may be a slice that ends well above the session's end, such as the
    /// rows an extended window adds above the mounted ones. `whole` walks every row: for rows a window is
    /// about to add, where the held rows at the end say nothing of those before them.
    func pending(_ rows: [TimelineRow], streaming: String?, whole: Bool = false) -> [Pending] {
        var result: [Pending] = []
        var heldInARow = 0
        var index = rows.count - 1
        while index >= 0, result.count < preparedLimit, whole || heldInARow < 8 {
            let row = rows[index]
            index -= 1
            if row.id == streaming { continue }
            let text: String, reply: Bool
            switch row.item {
            case .assistantMessage(let message, _): text = message; reply = true
            case .userMessage(let message, _): text = message; reply = false
            default: continue
            }
            let key = Key(rowID: row.id, slot: 0)
            if holds(key, revision: row.revision) { heldInARow += 1; continue }
            heldInARow = 0
            result.append(Pending(key: key, revision: row.revision, text: text, reply: reply))
        }
        return result
    }

    /// Parses, builds and measures the replies `pending` finds, off the main actor, and keeps them.
    /// Documents need the palette and sizes the reply width, both learnt from the first reply drawn;
    /// until then only the Markdown is prepared.
    func prepare(_ rows: [TimelineRow], streaming: String?, whole: Bool = false) async {
        let pending = pending(rows, streaming: streaming, whole: whole)
        guard !pending.isEmpty else { return }
        let palette = palette, width = replyWidth
        let work = Task.detached(priority: .utility) {
            TimelineRenderPreparation.prepare(pending, palette: palette, width: width)
        }
        let prepared = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        install(prepared)
    }

    func install(_ prepared: [TimelineRenderPreparation.Prepared]) {
        for reply in prepared {
            // Keep a newer revision or work the view already did for this revision while we prepared it.
            if let held = entries[reply.pending.key] {
                if held.revision > reply.pending.revision { continue }
                if held.revision == reply.pending.revision, held.markdown.holds(reply.pending.text) { continue }
            }
            let entry = entry(reply.pending.key, revision: reply.pending.revision)
            entry.markdown.install(reply.pending.text, blocks: reply.blocks)
            #if os(macOS)
            entry.markdown.install(tables: reply.tables, width: reply.width)
            #endif
            guard let palette = reply.palette else { continue }
            for section in reply.sections {
                entry.documents(section: section.id).install(section.document, blocks: section.blocks, palette: palette)
                if let width = reply.width, let size = section.size {
                    entry.sizes(section: section.id).store(size, of: section.document.text, width: width)
                }
            }
        }
    }
}

/// The work `TimelineRenderCache.prepare` does off the main actor: a reply's Markdown parsed, its text
/// sections built and measured, and on the Mac its tables shaped and laid out.
enum TimelineRenderPreparation {
    struct Section: @unchecked Sendable {
        let id: Int
        let blocks: [MarkdownBlock]
        let document: ReplyDocument
        let size: CGSize?
    }

    struct Prepared: @unchecked Sendable {
        let pending: TimelineRenderCache.Pending
        let blocks: [MarkdownBlock]
        let palette: ReplyPalette?
        let width: CGFloat?
        let sections: [Section]
        #if os(macOS)
        /// The reply's tables shaped, and laid out at the reply's width, by block index.
        let tables: (shaped: [TableCellText.Key: TableCellText.Shaped], geometries: [Int: TableGeometry])
        #endif
    }

    /// Stops early when cancelled; what it finished is still valid for its revisions.
    nonisolated static func prepare(_ pending: [TimelineRenderCache.Pending], palette: ReplyPalette?,
                                    width: CGFloat?) -> [Prepared] {
        #if os(macOS)
        let layout = ReplyTextLayout()
        #endif
        var result: [Prepared] = []
        for reply in pending {
            if Task.isCancelled { break }
            let blocks = MarkdownBlock.parse(reply.text)
            #if os(macOS)
            var shaped: [TableCellText.Key: TableCellText.Shaped] = [:]
            var geometries: [Int: TableGeometry] = [:]
            if reply.reply {
                let fontSize = TableCellText.fontSize
                for (section, block) in blocks.enumerated() {
                    guard case .table(let rows, _) = block else { continue }
                    geometries[section] = TableGeometry.build(rows: rows, width: width?.rounded(), fontSize: fontSize,
                                                             shaped: &shaped)
                }
            }
            #endif
            var sections: [Section] = []
            if let palette, reply.reply {
                for section in ReplyTextSection.split(blocks) where section.isText {
                    #if os(macOS)
                    guard let document = ReplyDocumentBuilder.prepared(section.blocks, palette: palette,
                                                                        section: section.id, geometries: geometries) else { continue }
                    var size: CGSize?
                    if let width {
                        layout.setText(document.text)
                        size = layout.size(width: width)
                    }
                    #else
                    guard let document = ReplyDocumentBuilder.prepared(section.blocks, palette: palette) else { continue }
                    let size: CGSize? = nil
                    #endif
                    sections.append(Section(id: section.id, blocks: section.blocks, document: document, size: size))
                }
            }
            #if os(macOS)
            result.append(Prepared(pending: reply, blocks: blocks, palette: palette, width: width, sections: sections,
                                   tables: (shaped, geometries)))
            #else
            result.append(Prepared(pending: reply, blocks: blocks, palette: palette, width: width, sections: sections))
            #endif
        }
        return result
    }
}

/// The render cache entry of the timeline row being drawn, for its Markdown views.
struct TimelineRenderRow: Equatable {
    let cache: TimelineRenderCache
    let key: TimelineRenderCache.Key
    let revision: Int

    @MainActor var entry: TimelineRenderCache.Entry { cache.entry(key, revision: revision) }

    static func == (a: Self, b: Self) -> Bool { a.cache === b.cache && a.key == b.key && a.revision == b.revision }
}

extension EnvironmentValues {
    /// The session's render cache, made once per session; nil outside a session timeline.
    @Entry var timelineRenderCache: TimelineRenderCache? = nil
    @Entry var timelineRenderRow: TimelineRenderRow? = nil
}
