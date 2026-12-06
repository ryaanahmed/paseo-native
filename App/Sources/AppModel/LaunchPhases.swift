/// Monotonic launch milestones. Security.framework runs outside the recorder's lock.
struct LaunchPhases: Sendable {
    enum Phase: String {
        case appInit, hosts, keychainLoad, keychainRead, keychainReadDone, hostsLoaded, modelBuilt, rootLayout
    }

    let entry: SuspendingClock.Instant
    private var phase = Phase.appInit
    private var hostsAt: Int?
    private var hostsLoadedAt: Int?
    private var modelAt: Int?
    private var layoutAt: Int?
    private var loadStarted: SuspendingClock.Instant?
    private var loadTime: Duration?
    private var readStarted: SuspendingClock.Instant?
    private var readTime: Duration = .zero
    private var calls = 0

    init(entry: SuspendingClock.Instant) { self.entry = entry }

    mutating func mark(_ next: Phase, at now: SuspendingClock.Instant) {
        switch next {
        case .appInit: break
        case .hosts:
            hostsAt = milliseconds(entry.duration(to: now))
        case .keychainLoad:
            loadStarted = now
            return
        case .keychainRead:
            calls += 1
            readStarted = now
            return
        case .keychainReadDone:
            if let start = readStarted { readTime += start.duration(to: now) }
            readStarted = nil
            return
        case .hostsLoaded:
            hostsLoadedAt = milliseconds(entry.duration(to: now))
        case .modelBuilt:
            modelAt = milliseconds(entry.duration(to: now))
        case .rootLayout:
            guard layoutAt == nil else { return }
            layoutAt = milliseconds(entry.duration(to: now))
            phase = .rootLayout
        }
        if layoutAt == nil { phase = next }
    }

    mutating func keychainLoaded(at now: SuspendingClock.Instant) {
        guard let start = loadStarted else { return }
        loadTime = start.duration(to: now)
        loadStarted = nil
    }

    func line(at now: SuspendingClock.Instant) -> String {
        let times = [hostsAt, hostsLoadedAt, modelAt, layoutAt].map { $0.map(String.init) ?? "-" }
        let load = loadTime ?? loadStarted.map { $0.duration(to: now) }
        let read = readTime + (readStarted.map { $0.duration(to: now) } ?? .zero)
        // Keychain work can overlap layout. Keep both the active operation and the layout timestamp.
        let phase: Phase = if readStarted != nil { .keychainRead } else if loadStarted != nil { .keychainLoad } else { self.phase }
        return "\(phase.rawValue) " + times.joined(separator: "/")
            + " \(calls)/\(milliseconds(read))/\(load.map { String(milliseconds($0)) } ?? "-")"
    }

    private func milliseconds(_ duration: Duration) -> Int { Int(duration / .milliseconds(1)) }
}
