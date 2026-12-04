import Foundation

/// A loop that runs while at least one window holds it, and only once however many windows do. A window's `.task`
/// calls `hold(running:)`, which returns when that task is cancelled. The first holder starts the loop as a task
/// this object owns; the last holder to leave cancels it. A second main window therefore shares the loop the
/// first one started instead of running its own.
@MainActor final class WindowLoop {
    private var holders = 0
    private var task: Task<Void, Never>?

    var isRunning: Bool { task != nil }

    func hold(running body: @escaping @MainActor () async -> Void) async {
        holders += 1
        if task == nil { task = Task { await body() } }

        // Held until the window's task is cancelled; the sleep ends at once on cancellation.
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }

        holders -= 1
        if holders == 0 {
            task?.cancel()
            task = nil
        }
    }
}
