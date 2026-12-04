import Foundation

/// Lets a poll loop sleep until its next due time and be woken before it: the page in front changed, or something
/// asked for a read. A wake that arrives while the loop is awake is kept, so its next sleep returns at once.
@MainActor final class LoopWake {
    /// Normally one: the loop. A wake resumes every sleeper, so none is left waiting forever.
    private var sleepers: [CheckedContinuation<Void, Never>] = []
    private var wokenWhileAwake = false

    func wake() {
        guard !sleepers.isEmpty else {
            wokenWhileAwake = true
            return
        }
        let waking = sleepers
        sleepers.removeAll(keepingCapacity: true)
        for sleeper in waking { sleeper.resume() }
    }

    /// Returns at `deadline`, at a wake, or when the task is cancelled, whichever comes first. A nil deadline waits
    /// for a wake or cancellation only; a deadline already past returns at once.
    func sleep(until deadline: Date?) async {
        // Even a sleep that ends at once yields, so a loop whose due time stays in the past cannot hold the main
        // actor; it would show as CPU, not as a hang.
        if wokenWhileAwake {
            wokenWhileAwake = false
            await Task.yield()
            return
        }
        guard !Task.isCancelled else { return }

        // The deadline is a one-shot timer that wakes the sleeper; it is cancelled when anything else wakes it first.
        var timer: Task<Void, Never>?
        if let deadline {
            let seconds = deadline.timeIntervalSinceNow
            guard seconds > 0 else {
                await Task.yield()
                return
            }
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                self?.wake()
            }
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { sleepers.append($0) }
        } onCancel: {
            Task { @MainActor [weak self] in self?.wake() }
        }
        timer?.cancel()
    }
}
