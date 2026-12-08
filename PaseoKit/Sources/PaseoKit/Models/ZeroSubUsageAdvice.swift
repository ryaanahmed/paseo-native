import Foundation

public struct ZeroSubUsageHistory: Codable, Equatable, Sendable {
    private struct WindowKey: Codable, Hashable, Sendable {
        let account: String
        let window: String
    }

    private struct Reading: Codable, Equatable, Sendable {
        let at: Date
        let used: Double
    }

    private struct WindowHistory: Codable, Equatable, Sendable {
        let resetsAt: Date
        var readings: [Reading]
    }

    private var windows: [WindowKey: WindowHistory] = [:]

    public init() {}

    public mutating func record(_ usage: ZeroSubUsage, now: Date) {
        // Keep one bounded history per current account window. Only provider readings advance it.
        let oldest = now.addingTimeInterval(-2 * 60 * 60)
        var current: [WindowKey: WindowHistory] = [:]
        for account in usage.accounts {
            for window in account.windows {
                let key = WindowKey(account: account.id, window: window.id)
                guard let resetsAt = window.resetsAt, resetsAt > now else { continue }
                var history = windows[key].flatMap { $0.resetsAt == resetsAt ? $0 : nil }
                    ?? WindowHistory(resetsAt: resetsAt, readings: [])
                history.readings.removeAll { $0.at < oldest }
                if let at = account.readAt, at >= oldest, at.timeIntervalSince(now) <= 30,
                   history.readings.last.map({ $0.at < at }) ?? true {
                    // A redeemed reset can lower utilization before the reported reset time moves.
                    if let last = history.readings.last, window.usedPercent < last.used {
                        history.readings.removeAll()
                    }
                    history.readings.append(Reading(at: at, used: window.usedPercent))
                    history.readings = Array(history.readings.suffix(24))
                }
                if !history.readings.isEmpty { current[key] = history }
            }
        }
        windows = current
    }

    fileprivate func exhaustion(for window: ZeroSubUsage.Window, on account: ZeroSubUsage.Account, now: Date) -> Date? {
        guard let reset = window.resetsAt, reset > now,
              let history = windows[WindowKey(account: account.id, window: window.id)],
              history.resetsAt == reset, let first = history.readings.first, let last = history.readings.last,
              last.used == window.usedPercent, last.at == account.readAt, now.timeIntervalSince(last.at) <= 21 * 60
        else { return nil }
        let elapsed = last.at.timeIntervalSince(first.at)
        guard elapsed >= 5 * 60 else { return nil }
        let rate = (last.used - first.used) / elapsed
        if rate <= 0 { return .distantFuture }
        return max(now, last.at.addingTimeInterval((100 - last.used) / rate))
    }
}

public enum ZeroSubUsagePool: String, CaseIterable, Identifiable, Sendable {
    case fable, opus, codex

    public var id: String { rawValue }

    fileprivate var provider: ZeroSubUsage.Account.Provider { self == .codex ? .codex : .claude }
}

public enum ZeroSubUsageProjection: Equatable, Sendable {
    case runsOut(Date)
    case holdsUntilReset
    case insufficientReadings
}

public struct ZeroSubPoolSummary: Identifiable, Sendable {
    public var id: ZeroSubUsagePool { pool }
    public let pool: ZeroSubUsagePool
    public let ready: Int
    public let total: Int
    public let percentLeft: Double?
    public let nextReset: Date?
    public let projection: ZeroSubUsageProjection
}

public enum ZeroSubResetAdvice: Equatable, Sendable {
    case spend(accountID: String)
    case noResetNeeded
    case keepForOpus
    case noEligibleReset
    case insufficientReadings
}

extension ZeroSubUsage.Account {
    /// The windows that describe usage at `now`. A signed-out account is not read, so the windows the plugin
    /// still sends for it are an old reading of unknown age; a window whose reset time has passed has rolled
    /// over and its percentage no longer applies. Every reader of usage goes through this.
    public func currentWindows(now: Date) -> [ZeroSubUsage.Window] {
        guard status != .signedOut else { return [] }
        return windows.filter { $0.resetsAt.map { $0 > now } ?? true }
    }

    public func fiveHourWindow(now: Date) -> ZeroSubUsage.Window? {
        currentWindows(now: now).first { $0.id == "five_hour" || ($0.id == "primary" && $0.label == "5-hour") }
    }

    public func weeklyWindow(now: Date) -> ZeroSubUsage.Window? {
        currentWindows(now: now).first {
            $0.id == "seven_day" || (["primary", "secondary"].contains($0.id) && $0.label == "Weekly")
        }
    }

    /// The weekly quota that only Fable draws on, when the provider reports one.
    public func fableWindow(now: Date) -> ZeroSubUsage.Window? {
        currentWindows(now: now).first { $0.id == "seven_day_overage_included" || isScopedWindow($0.id, model: "fable") }
    }

    fileprivate var isAvailable: Bool { status == .ready || status == .limited }

    public func hasFableSpentWithSharedQuota(now: Date) -> Bool {
        guard provider == .claude, isAvailable else { return false }
        let fable = capacity(for: .fable, now: now)
        let opus = capacity(for: .opus, now: now)
        return fable.blocked && !opus.blocked && (opus.percentLeft ?? 0) > 0
    }

    fileprivate func capacity(for pool: ZeroSubUsagePool, now: Date) -> AccountCapacity {
        let windows = currentWindows(now: now)

        // Shared caps still apply when the provider supplies a narrower model window.
        let scoped = windows.filter { window in
            switch pool {
            case .fable:
                window.id == "seven_day_overage_included" || isScopedWindow(window.id, model: "fable")
            case .opus:
                isScopedWindow(window.id, model: "opus")
            case .codex:
                false
            }
        }
        let active: [ZeroSubUsage.Window]
        if pool == .codex {
            active = windows
        } else {
            let shared = windows.filter { window in
                // Unknown scopes do not establish a narrower quota, matching ZeroSub routing.
                !["fable", "opus", "sonnet", "haiku"].contains { isScopedWindow(window.id, model: $0) }
                    && window.id != "seven_day_overage_included"
            }
            active = shared + scoped
        }
        let full = active.filter { $0.usedPercent >= 100 }
        let scopedUntil = modelLimits?[pool.rawValue]
        let modelLimit = scopedUntil.flatMap { $0 > now ? $0 : nil }
        let blocked = status == .limited || modelLimit != nil || !full.isEmpty
        let endOfBlock = ([limitedUntil, modelLimit] + full.map(\.resetsAt)).compactMap { $0 }.filter { $0 > now }.max()
        let measured = !active.isEmpty &&
            (pool != .fable || !scoped.isEmpty) && (pool != .opus || weeklyWindow(now: now) != nil)
        let percentLeft = measured ? active.map { 100 - $0.usedPercent }.min() : nil
        return AccountCapacity(windows: active, blocked: blocked, limitResets: endOfBlock,
                               percentLeft: blocked ? 0 : percentLeft)
    }
}

private func isScopedWindow(_ id: String, model: String) -> Bool {
    id.range(of: "^(seven_day|weekly)_\(model)(_[0-9][a-z0-9_]*)?$", options: .regularExpression) != nil
}

private struct AccountCapacity {
    let windows: [ZeroSubUsage.Window]
    let blocked: Bool
    let limitResets: Date?
    let percentLeft: Double?
}

public func summarizeZeroSubPools(_ usage: ZeroSubUsage, history: ZeroSubUsageHistory, now: Date) -> [ZeroSubPoolSummary] {
    ZeroSubUsagePool.allCases.compactMap { pool in
        let accounts = usage.accounts.filter { $0.provider == pool.provider }
        guard !accounts.isEmpty else { return nil }
        // An older plugin may have neither scoped readings nor model limit state.
        if pool == .fable && !accounts.contains(where: {
            $0.modelLimits != nil || $0.windows.contains { isScopedWindow($0.id, model: "fable") || $0.id == "seven_day_overage_included" }
        }) { return nil }
        let capacities = accounts.filter(\.isAvailable).map { ($0, $0.capacity(for: pool, now: now)) }
        let percentages = capacities.compactMap { $0.1.percentLeft }
        let ready = capacities.count(where: { !$0.1.blocked })
        let percentLeft = !percentages.isEmpty && percentages.count == capacities.count
            ? percentages.reduce(0, +) / Double(percentages.count) : nil
        let nextReset = capacities.flatMap { _, capacity in
            capacity.windows.compactMap(\.resetsAt) + [capacity.limitResets].compactMap { $0 }
        }.min()
        // An account runs out at its first binding cap. The pool runs out when its last ready account does.
        let times = capacities.compactMap { account, capacity -> Date? in
            if capacity.blocked { return now }
            guard capacity.percentLeft != nil else { return nil }
            let predictions = capacity.windows.compactMap { history.exhaustion(for: $0, on: account, now: now) }
            guard predictions.count == capacity.windows.count else { return nil }
            return predictions.min()
        }
        let projection: ZeroSubUsageProjection
        if let last = times.max(), let nextReset, last >= nextReset {
            projection = .holdsUntilReset
        } else if let last = times.max(), times.count == capacities.count, last == now || nextReset != nil {
            projection = .runsOut(last)
        } else {
            projection = .insufficientReadings
        }
        return ZeroSubPoolSummary(pool: pool, ready: ready, total: accounts.count, percentLeft: percentLeft,
                                  nextReset: nextReset, projection: projection)
    }
}

public func sortedZeroSubAccounts(_ accounts: [ZeroSubUsage.Account], now: Date) -> [ZeroSubUsage.Account] {
    accounts.sorted { left, right in
        // A signed-out account's limits are as unknown as its windows, so it sorts with the unusable accounts.
        func priority(_ account: ZeroSubUsage.Account) -> Int {
            if account.status == .signedOut { return 2 }
            if account.status == .limited || account.modelLimits?.values.contains(where: { $0 > now }) == true
                || account.currentWindows(now: now).contains(where: { $0.usedPercent >= 100 }) {
                return 0
            }
            return account.status == .ready ? 1 : 2
        }

        if priority(left) != priority(right) { return priority(left) < priority(right) }
        let leftUsed = left.currentWindows(now: now).map(\.usedPercent).max() ?? -1
        let rightUsed = right.currentWindows(now: now).map(\.usedPercent).max() ?? -1
        return leftUsed == rightUsed ? left.id < right.id : leftUsed > rightUsed
    }
}

public func adviseZeroSubReset(_ usage: ZeroSubUsage, pools: [ZeroSubPoolSummary], now: Date) -> ZeroSubResetAdvice? {
    guard let balances = usage.bankedResets, !balances.isEmpty else { return nil }
    let hasOpus = pools.first { $0.pool == .opus }.map { $0.ready > 0 } ?? false
    let shortages = pools.filter {
        if case .runsOut = $0.projection { return true }
        return false
    }
    let candidates = usage.accounts.filter { account in
        account.isAvailable && account.resetEligible == true && (account.resetExpiresAt.map { $0 > now } ?? true) &&
            (!hasOpus || account.provider != .claude) &&
            balances.contains { $0.provider == account.provider && $0.available > 0 } &&
            shortages.contains { $0.pool.provider == account.provider }
    }
    let best = candidates.sorted { left, right in
        let leftAgents = left.liveAgentCount ?? 0
        let rightAgents = right.liveAgentCount ?? 0
        if leftAgents != rightAgents { return leftAgents > rightAgents }
        let leftUsed = left.weeklyWindow(now: now)?.usedPercent ?? -1
        let rightUsed = right.weeklyWindow(now: now)?.usedPercent ?? -1
        if leftUsed != rightUsed { return leftUsed > rightUsed }
        let leftReset = left.weeklyWindow(now: now)?.resetsAt ?? left.limitedUntil ?? .distantPast
        let rightReset = right.weeklyWindow(now: now)?.resetsAt ?? right.limitedUntil ?? .distantPast
        if leftReset != rightReset { return leftReset > rightReset }
        let leftExpiry = left.resetExpiresAt ?? .distantFuture
        let rightExpiry = right.resetExpiresAt ?? .distantFuture
        return leftExpiry == rightExpiry ? left.id < right.id : leftExpiry < rightExpiry
    }.first
    if let best { return .spend(accountID: best.id) }
    if shortages.contains(where: { $0.pool == .codex || !hasOpus }) { return .noEligibleReset }
    if shortages.contains(where: { $0.pool == .fable }) && hasOpus { return .keepForOpus }
    if pools.contains(where: { $0.projection == .insufficientReadings }) { return .insufficientReadings }
    return .noResetNeeded
}
