import PaseoKit
import SwiftUI

/// What one session's reply rows computed to draw themselves: parsed Markdown, attributed text and
/// measured sizes, kept by row id and slot so they outlive the row's view. A reply or a message uses
/// slot 0; a tool row keeps its preview text in `toolTextSlot` and its Markdown preview in
/// `toolMarkdownSlot`. A row that the lazy stack
/// let go and mounts again finds its work here. Each entry records the row revision it was last asked
/// for; a new revision rebuilds incrementally from what the entry holds (a streamed reply reparses its
/// open tail), and sizes are kept per document and width.
///
/// Bounded: past `limit` entries, the least recently used quarter is dropped. Replies and Markdown tool
/// previews that arrive are prepared off the main actor (`prepare`), newest first, up to
/// `preparedLimit` at a time.
@MainActor final class TimelineRenderCache {
    struct Key: Hashable {
        let rowID: String
        /// Which Markdown view of the row; a reply has one.
        let slot: Int
    }

    /// A tool row's preview text: a diff, input fields or a log.
    nonisolated static let toolTextSlot = 1
    /// A tool row's Markdown preview: a fetch result, a plain-text result or an unknown tool's output.
    nonisolated static let toolMarkdownSlot = 2

    @MainActor final class Entry {
        fileprivate(set) var revision: Int
        fileprivate var lastUse = 0
        let markdown = MarkdownRenderCache()
        /// A tool row's preview text (a diff, input fields or a log), made when a tool row first asks.
        private(set) lazy var toolText = ToolTextCache()
        private var documentCaches: [Int: ReplyDocumentCache] = [:]
        private var sizeCaches: [Int: ReplyTextSizes] = [:]
        /// The prepared document covers every block of this revision, including inline tables.
        fileprivate var measuredReplyRevision: Int?
        fileprivate func replyHeight(width: CGFloat) -> CGFloat? {
            guard measuredReplyRevision == revision else { return nil }
            return sizeCaches[0]?.height(at: width)
        }

        fileprivate weak var cache: TimelineRenderCache?
        /// Whether this entry's text is a tool preview's, laid out at the tool preview width.
        private let toolPreview: Bool

        fileprivate init(revision: Int, cache: TimelineRenderCache, toolPreview: Bool) {
            self.revision = revision
            self.cache = cache
            self.toolPreview = toolPreview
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
            sizes.measuresToolPreview = toolPreview
            sizeCaches[section] = sizes
            return sizes
        }
    }

    let limit: Int
    let preparedLimit: Int
    /// The width the latest reply was measured at: the reading column, for measuring ahead.
    var replyWidth: CGFloat?
    /// The width the latest Markdown tool preview was laid out at: a tool group's column, narrower than
    /// the reply column, for measuring previews ahead.
    var toolWidth: CGFloat?
    /// The palette the latest reply was built with, for building ahead in the same appearance.
    var palette: ReplyPalette?
    private var entries: [Key: Entry] = [:]
    private var uses = 0

    /// A preparation running off the main actor, and the slots it will fill.
    private struct Batch {
        let serial: Int
        let task: Task<Void, Never>
    }
    private var batches: [Key: Batch] = [:]
    private var batchSerial = 0
    /// Tool previews that asked to be prepared since the last flush, and the flush that will take them.
    private var requested: [Pending] = []
    private var flush: Task<Void, Never>?

    init(limit: Int = 1_000, preparedLimit: Int = 200) {
        self.limit = limit
        self.preparedLimit = preparedLimit
    }

    var count: Int { entries.count }

    /// Only a single continuous text section measures the whole reply. Media has its own layout.
    func replyHeight(_ row: TimelineRow, width: CGFloat) -> CGFloat? {
        guard let entry = entries[Key(rowID: row.id, slot: 0)], entry.revision == row.revision else { return nil }
        return entry.replyHeight(width: width)
    }

    /// The entry for a row's slot, made when missing. Reading it marks it used.
    func entry(_ key: Key, revision: Int) -> Entry {
        uses += 1
        if let entry = entries[key] {
            entry.lastUse = uses
            if entry.revision != revision { entry.revision = revision }
            return entry
        }
        let entry = Entry(revision: revision, cache: self, toolPreview: key.slot == Self.toolMarkdownSlot)
        entry.lastUse = uses
        entries[key] = entry
        if entries.count > limit { evict() }
        return entry
    }

    /// Whether the slot holds work for this revision of its row.
    func holds(_ key: Key, revision: Int) -> Bool { entries[key]?.revision == revision }

    /// Whether the slot holds the Markdown of `text` parsed. It reads no entry as used and changes no
    /// revision, so a preview can ask before it decides whether to draw.
    func holdsMarkdown(_ key: Key, text: String) -> Bool { entries[key]?.markdown.holds(text) == true }

    /// Drops the least recently used quarter, so eviction runs once per `limit / 4` new entries.
    private func evict() {
        let keep = limit - limit / 4
        let byUse = entries.sorted { $0.value.lastUse > $1.value.lastUse }
        for (key, _) in byUse.dropFirst(keep) { entries[key] = nil }
    }

    // MARK: Preparing replies that arrive

    /// A row to prepare, as it stands at one revision. `reply`: its text sections are built and measured
    /// and its tables laid out, as a reply or a Markdown tool preview draws them; false for a sent
    /// message, which only needs its Markdown (its bubble looks for a table).
    struct Pending: Sendable {
        let key: Key
        let revision: Int
        let text: String
        let reply: Bool
    }

    /// The replies, messages and Markdown tool previews to prepare for this revision of the rows, newest
    /// first. The caller passes the tool rows it draws expanded. It walks back from the end and stops
    /// after eight rows in a row that the cache already holds, so a streamed chunk or an appended row
    /// costs a few lookups, not a walk of the session; at most `preparedLimit` rows.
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
            switch row.item {
            case .assistantMessage(let text, _):
                let key = Key(rowID: row.id, slot: 0)
                if holds(key, revision: row.revision) { heldInARow += 1; continue }
                heldInARow = 0
                result.append(Pending(key: key, revision: row.revision, text: text, reply: true))
            case .userMessage(let text, _):
                let key = Key(rowID: row.id, slot: 0)
                if holds(key, revision: row.revision) { heldInARow += 1; continue }
                heldInARow = 0
                result.append(Pending(key: key, revision: row.revision, text: text, reply: false))
            #if os(macOS)
            case .toolCall(_, _, _, let detail, _, _):
                // A tool row's revision moves with its status, so its preview is held by its text.
                guard let text = ToolPreview.markdown(detail) else { continue }
                let key = Key(rowID: row.id, slot: Self.toolMarkdownSlot)
                if holdsMarkdown(key, text: text) { heldInARow += 1; continue }
                heldInARow = 0
                result.append(Pending(key: key, revision: row.revision, text: text, reply: true))
            #endif
            default:
                continue
            }
        }
        return result
    }

    /// Parses, builds and measures the rows `pending` finds, off the main actor, and keeps them. Rows
    /// already in a running preparation are left to it. Documents need the palette and sizes a width:
    /// the reply width for replies and the tool width for tool previews, each learnt from the first one
    /// drawn; until then only the Markdown is prepared.
    func prepare(_ rows: [TimelineRow], streaming: String?, whole: Bool = false) async {
        let pending = pending(rows, streaming: streaming, whole: whole).filter { batches[$0.key] == nil }
        guard !pending.isEmpty else { return }
        let batch = start(pending, priority: .utility)
        await withTaskCancellationHandler { await batch.value } onCancel: { batch.cancel() }
    }

    /// Returns once a tool preview's Markdown is prepared: at once when the slot holds it, otherwise
    /// after the preparation that has it in hand, or a new one. Previews that ask in the same pass are
    /// prepared together. It waits at most three times, so a preparation that installs nothing for
    /// this text (a newer revision arrived meanwhile) cannot keep it waiting.
    func prepareToolMarkdown(_ row: Pending) async {
        for _ in 0..<3 {
            if Task.isCancelled || holdsMarkdown(row.key, text: row.text) { return }
            if let batch = batches[row.key] {
                await batch.task.value
                continue
            }
            if !requested.contains(where: { $0.key == row.key }) { requested.append(row) }
            await (flush ?? startFlush()).value
        }
    }

    /// Prepares the previews that asked, once the rest of the previews mounting in this pass have asked
    /// too: their tasks start one after another, and the flush yields behind them.
    private func startFlush() -> Task<Void, Never> {
        let flush = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            self.flush = nil
            let rows = self.requested.filter { self.batches[$0.key] == nil && !self.holdsMarkdown($0.key, text: $0.text) }
            self.requested = []
            guard !rows.isEmpty else { return }
            await self.start(rows, priority: .userInitiated).value
        }
        self.flush = flush
        return flush
    }

    /// Starts one preparation off the main actor for `pending` and installs what it makes, a round of
    /// rows at a time (one row per core). Each round is installed as it finishes and wakes the previews
    /// waiting for its rows, so the views that draw them mount over several passes rather than all in
    /// one: fifty Markdown previews swapping in together held the main thread for 0.66 s. Its rows are
    /// marked as in hand until their round ends, so a preview or a second walk waits for it instead of
    /// preparing them again. Cancelling the returned task cancels every round; a round installs what it
    /// finished.
    private func start(_ pending: [Pending], priority: TaskPriority) -> Task<Void, Never> {
        batchSerial += 1
        let serial = batchSerial
        let size = TimelineRenderPreparation.roundSize
        var rounds: [Task<Void, Never>] = []
        for first in stride(from: 0, to: pending.count, by: size) {
            let rows = Array(pending[first..<min(first + size, pending.count)])
            let previous = rounds.last
            let round = Task { @MainActor [weak self] in
                if let previous { await previous.value }
                guard let self else { return }
                defer { for row in rows where self.batches[row.key]?.serial == serial { self.batches[row.key] = nil } }
                guard !Task.isCancelled else { return }
                // The first previews to mount report the tool column's width as their layout ends, which
                // can come after this task was started; one turn of the main actor lets that report land.
                if self.toolWidth == nil, rows.contains(where: { $0.key.slot == Self.toolMarkdownSlot }) {
                    await Task.yield()
                }
                let palette = self.palette, width = self.replyWidth, toolWidth = self.toolWidth
                let work = Task.detached(priority: priority) {
                    TimelineRenderPreparation.prepare(rows, palette: palette, width: width, toolWidth: toolWidth)
                }
                let prepared = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                self.install(prepared)
            }
            for row in rows { batches[row.key] = Batch(serial: serial, task: round) }
            rounds.append(round)
        }
        let all = rounds
        return Task { @MainActor in
            await withTaskCancellationHandler {
                for round in all { await round.value }
            } onCancel: {
                for round in all { round.cancel() }
            }
        }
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
                    if section.id == 0, section.blocks.count == reply.blocks.count {
                        entry.measuredReplyRevision = reply.pending.revision
                    }
                }
            }
        }
    }
}

/// The work `TimelineRenderCache.prepare` does off the main actor: a reply's or a tool preview's
/// Markdown parsed, its text sections built and measured, and on the Mac its tables shaped and laid out.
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

    /// The rows prepared side by side: one per core.
    nonisolated static var roundSize: Int { max(1, ProcessInfo.processInfo.activeProcessorCount) }

    /// Prepares each row on its own core, as many rows at a time as there are cores, so a page of fifty
    /// tool previews takes about the time of a few. Rows in the tool preview slot are measured at
    /// `toolWidth`, the rest at `width`. Stops after the round it is in when cancelled; what it finished
    /// is still valid for its revisions.
    nonisolated static func prepare(_ pending: [TimelineRenderCache.Pending], palette: ReplyPalette?,
                                    width: CGFloat?, toolWidth: CGFloat? = nil) -> [Prepared] {
        let round = roundSize
        var result: [Prepared] = []
        var first = 0
        while first < pending.count, !Task.isCancelled {
            let rows = Array(pending[first..<min(first + round, pending.count)])
            let made = UnsafeMutableBufferPointer<Prepared?>.allocate(capacity: rows.count)
            made.initialize(repeating: nil)
            DispatchQueue.concurrentPerform(iterations: rows.count) { index in
                let row = rows[index]
                let rowWidth = row.key.slot == TimelineRenderCache.toolMarkdownSlot ? toolWidth : width
                made[index] = prepare(row, palette: palette, width: rowWidth)
            }
            result += made.compactMap { $0 }
            _ = made.deinitialize()
            made.deallocate()
            first += round
        }
        return result
    }

    /// One row's Markdown parsed, its text sections built and measured at `width`, and on the Mac its
    /// tables shaped and laid out. It touches nothing shared, so rows can be prepared side by side.
    nonisolated private static func prepare(_ reply: TimelineRenderCache.Pending, palette: ReplyPalette?,
                                            width: CGFloat?) -> Prepared {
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
        let layout = ReplyTextLayout()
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
        return Prepared(pending: reply, blocks: blocks, palette: palette, width: width, sections: sections,
                        tables: (shaped, geometries))
        #else
        return Prepared(pending: reply, blocks: blocks, palette: palette, width: width, sections: sections)
        #endif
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
