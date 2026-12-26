import Foundation
import PaseoKit

/// Only a confirmed history has a read time. A recent file keeps the original session envelope.
actor InboxListCache {
    struct Saved: Sendable {
        let served: InboxServed
        let readAt: Date?
    }

    private struct Key: Hashable {
        let host: String
        let history: Bool
    }

    private let directory: URL
    private var written: [Key: InboxServed] = [:]
    private var pending: [Key: Saved] = [:]
    private var lastWrite: ContinuousClock.Instant?
    private var timer: Task<Void, Never>?

    init(directory: URL) {
        self.directory = directory
    }

    deinit { timer?.cancel() }

    nonisolated func file(_ host: String, history: Bool = false) -> URL {
        // Server IDs are opaque. Never interpret one as a path.
        let name = Data(host.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return directory.appendingPathComponent(name + (history ? ".history.json" : ".json"))
    }

    func read(_ host: String, history: Bool = false) -> Saved? {
        let key = Key(host: host, history: history)
        if let saved = pending[key] { return saved }
        guard let bytes = try? Data(contentsOf: file(host, history: history)),
              let frame = try? JSONDecoder().decode(JSONValue.self, from: bytes),
              frame["type"]?.stringValue == "session",
              let output = frame["message"]?["payload"]?["output"],
              output["host"] == .string(host) || (!history && output["host"] == nil && output["token"] == nil),
              let rows = output["conversations"]?.arrayValue,
              let served = InboxServed(token: output["token"]?.stringValue, rows: rows,
                                       seats: output["seats"]?.arrayValue ?? []) else { return nil }
        let date = output["readAt"]?.dateValue
        guard history == (date != nil) else { return nil }
        written[key] = served
        return Saved(served: served, readAt: date)
    }

    // Enqueue both halves of one publication before another poll or forget can intervene.
    func receivePoll(host: String, recent: InboxServed?, history: InboxServed?, readAt: Date?) {
        if let recent { receive(recent, host: host) }
        if let history, let readAt { receive(history, host: host, readAt: readAt) }
    }

    func receive(_ served: InboxServed, host: String, readAt: Date? = nil) {
        let key = Key(host: host, history: readAt != nil)
        if written[key]?.matches(served) == true {
            pending[key] = nil
            return
        }
        pending[key] = Saved(served: served, readAt: readAt)
        guard timer == nil else { return }

        // A single deadline drains every host and scope, even if polling stops.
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
        for (key, saved) in pending {
            do {
                try write(saved, for: key)
                written[key] = saved.served
                lastWrite = .now
                pending[key] = nil
            } catch {
                // Leave this file pending for the next flush without blocking the other scope.
            }
        }
    }

    private func write(_ saved: Saved, for key: Key) throws {
        var output: [String: JSONValue] = ["host": .string(key.host), "conversations": .array(saved.served.rows),
                                           "seats": .array(saved.served.seats)]
        output["token"] = saved.served.token.map(JSONValue.string)
        output["readAt"] = saved.readAt.map { .string($0.ISO8601Format()) }
        let frame: JSONValue = ["type": "session", "message": ["payload": ["output": .object(output)]]]
        let data = try JSONEncoder().encode(frame)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = file(key.host, history: key.history)
        #if os(iOS)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    func remove(_ host: String) {
        for history in [false, true] {
            let key = Key(host: host, history: history)
            pending[key] = nil
            written[key] = nil
            try? FileManager.default.removeItem(at: file(host, history: history))
        }
    }
}
