#if os(macOS)
import PaseoKit
import SwiftUI

@MainActor @Observable final class FileViewerStore {
    enum Request: Equatable { case open, check, reload }

    struct Source {
        let host: HostStore
        let cwd: String
        let path: String
        let palette: ReplyPalette
    }

    private struct Metadata: Equatable {
        let size: Int
        let modifiedAt: Date?
    }

    private(set) var content: FileContent?
    private(set) var text: String?
    private(set) var html: String?
    private(set) var lineCount = 0
    private(set) var revision = UUID()
    private(set) var error: String?
    let markdown = FileMarkdownCache()

    @ObservationIgnored private var metadata: Metadata?
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var pendingReload: Source?
    @ObservationIgnored private var polling: Task<Void, Never>?

    func setFocused(_ focused: Bool, source: Source) {
        guard focused != (polling != nil) else { return }
        polling?.cancel()
        polling = nil
        guard focused else {
            pendingReload = nil
            return
        }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                self?.request(.check, source: source)
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
            }
        }
    }

    func stop() {
        polling?.cancel()
        polling = nil
        pendingReload = nil
        request?.cancel()
    }

    func request(_ intent: Request, source: Source) {
        if intent == .open, content != nil { return }
        if intent == .check, content == nil, error == nil { return }
        guard request == nil else {
            if intent == .reload { pendingReload = source }
            return
        }
        request = Task { [weak self] in
            guard let self else { return }
            defer {
                self.request = nil
                if let pendingReload = self.pendingReload {
                    self.pendingReload = nil
                    self.request(.reload, source: pendingReload)
                }
            }
            guard !Task.isCancelled else { return }
            await self.load(intent, source: source)
        }
    }

    private func load(_ intent: Request, source: Source) async {
        let host = source.host, cwd = source.cwd, path = source.path
        var listed: Metadata?
        do {
            if intent == .check {
                guard polling != nil,
                      let entry = try await host.fileEntry(cwd: cwd, path: path),
                      !entry.isDirectory, polling != nil, !Task.isCancelled else { return }
                listed = Metadata(size: entry.size, modifiedAt: entry.modifiedAt)
                guard listed != metadata else { return }
            }
            let loaded = try await host.readFileWithModifiedTime(cwd: cwd, path: path, maxBytes: 16 * 1024 * 1024)
            guard !Task.isCancelled else { return }

            let previous = content
            let palette = source.palette
            let work = Task.detached(priority: intent == .check ? .utility : .userInitiated) { () -> Prepared? in
                guard !Task.isCancelled else { return nil }
                if let previous, previous.kind == loaded.content.kind, previous.data == loaded.content.data { return nil }
                return Prepared(content: loaded.content, path: path, palette: palette)
            }
            let prepared = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            // Prefer the version that came with the bytes. Older daemons may only date the listing.
            metadata = Metadata(size: loaded.content.size, modifiedAt: loaded.modifiedAt ?? listed?.modifiedAt)
            error = nil
            if let prepared {
                if let markdown = prepared.markdown, let text = prepared.text {
                    self.markdown.install(markdown, text: text, palette: palette)
                }
                var transaction = Transaction()
                transaction.scrollContentOffsetAdjustmentBehavior = .disabled
                withTransaction(transaction) {
                    text = prepared.text
                    html = prepared.html
                    lineCount = prepared.lineCount
                    content = loaded.content
                    revision = UUID()
                }
            }
        } catch {
            // Keep the displayed file and its version so the next check can retry.
            if !Task.isCancelled, content == nil, intent != .check { self.error = "\(error)" }
        }
    }

    private struct Prepared: Sendable {
        let text: String?
        let html: String?
        let lineCount: Int
        let markdown: FileMarkdownCache.Prepared?

        init(content: FileContent, path: String, palette: ReplyPalette) {
            text = content.text
            lineCount = text?.split(separator: "\n", omittingEmptySubsequences: false).count ?? 0
            let ext = (path as NSString).pathExtension.lowercased()
            if let text, ["md", "markdown"].contains(ext) {
                markdown = FileMarkdownCache.Prepared(text, palette: palette)
            } else {
                markdown = nil
            }
            html = ["html", "htm"].contains(ext) ? text.map(VisualizationWebController.document) : nil
        }
    }
}

/// The window mounts only its selected tab. Keep recent documents and their read metadata so
/// selecting a tab again can check its version before downloading it.
@MainActor final class FileViewerCache {
    private struct Key: Equatable {
        let host: String
        let cwd: String
        let path: String
    }

    private var recent: [(key: Key, viewer: FileViewerStore)] = []

    func activate(_ source: FileViewerStore.Source, viewer: FileViewerStore) -> FileViewerStore {
        let key = Key(host: source.host.id, cwd: source.cwd, path: source.path)
        let selected = recent.firstIndex { $0.key == key }.map { recent.remove(at: $0).viewer } ?? viewer
        recent.append((key, selected))
        if recent.count > 6 { recent.removeFirst() }
        return selected
    }
}

extension EnvironmentValues {
    @Entry var fileViewerCache: FileViewerCache? = nil
}
#endif
