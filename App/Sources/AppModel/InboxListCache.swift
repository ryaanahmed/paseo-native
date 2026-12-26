import Foundation
import PaseoKit

/// Keep the daemon frame intact. Its request ID changes on every poll, so compare
/// the decoded list when deciding whether a new frame belongs on disk.
actor InboxListCache {
    private let directory: URL
    private var written: (host: String, list: InboxList)?
    private var pending: (host: String, list: InboxList, data: Data)?
    private var lastWrite: ContinuousClock.Instant?
    private var timer: Task<Void, Never>?

    init(directory: URL) {
        self.directory = directory
    }

    deinit { timer?.cancel() }

    nonisolated func file(_ host: String) -> URL {
        // Server IDs are opaque. Never interpret one as a path.
        let name = Data(host.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return directory.appendingPathComponent(name + ".json")
    }

    func read(_ host: String) -> InboxList? {
        guard let bytes = try? Data(contentsOf: file(host)),
              let frame = try? JSONDecoder().decode(JSONValue.self, from: bytes),
              frame["type"]?.stringValue == "session",
              let output = frame["message"]?["payload"]?["output"],
              let list = InboxList(output) else { return nil }
        written = (host, list)
        return list
    }

    func receive(_ data: Data, list: InboxList, host: String) {
        if written?.host == host && written?.list == list {
            pending = nil
            timer?.cancel()
            timer = nil
            return
        }
        pending = (host, list, data)
        guard timer == nil else { return }

        // Coalesce changes through the next allowed write, even if polling stops.
        if let lastWrite, lastWrite + .seconds(30) > .now {
            timer = Task { [weak self] in
                do { try await Task.sleep(until: lastWrite + .seconds(30), clock: .continuous) }
                catch { return }
                guard !Task.isCancelled else { return }
                await self?.flush()
            }
        } else {
            flush()
        }
    }

    func flush() {
        timer?.cancel()
        timer = nil
        guard let pending else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = file(pending.host)
            #if os(iOS)
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            try pending.data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try pending.data.write(to: url, options: .atomic)
            #endif
            written = (pending.host, pending.list)
            lastWrite = .now
            self.pending = nil
        } catch {
            // The live list stays usable. A later read or background flush retries.
        }
    }

    func remove(_ host: String) {
        if pending?.host == host {
            timer?.cancel()
            timer = nil
            pending = nil
        }
        if written?.host == host { written = nil }
        try? FileManager.default.removeItem(at: file(host))
    }
}
