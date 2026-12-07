import Dispatch
import Network

/// Wakes pending reconnects when the system reports a new usable network path.
public final class NetworkPathRecovery {
    private let cancel: () -> Void

    @MainActor public convenience init(onRecovery: @escaping @MainActor () -> Void) {
        let monitor = NWPathMonitor()
        self.init(startUpdates: { receive in
            monitor.pathUpdateHandler = { path in
                let isSatisfied = path.status == .satisfied
                DispatchQueue.main.async { receive(isSatisfied) }
            }
            monitor.start(queue: DispatchQueue(label: "paseo.network-path"))
            return { monitor.cancel() }
        }, onRecovery: onRecovery)
    }

    @MainActor init(
        startUpdates: (@escaping @MainActor @Sendable (Bool) -> Void) -> () -> Void,
        onRecovery: @escaping @MainActor () -> Void
    ) {
        var receivedInitialPath = false
        cancel = startUpdates { isSatisfied in
            // The first update is the baseline. Hosts already probe at launch.
            guard receivedInitialPath else {
                receivedInitialPath = true
                return
            }
            if isSatisfied { onRecovery() }
        }
    }

    deinit { cancel() }
}
