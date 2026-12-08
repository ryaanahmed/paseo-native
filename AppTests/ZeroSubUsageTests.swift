import Foundation
import Testing
@testable import PaseoKit

struct ZeroSubUsageTests {
    @Test func decodesUsageWindowsAndSelectedAccount() throws {
        let output = try JSONValue.parse("""
        {
          "accounts": [
            {"id":"one","family":"claude","label":"Personal","status":"limited","usage":{
              "windows":[
                {"id":"five_hour","label":"5-hour","usedPercent":100,"resetsAt":"2026-12-04T09:00:00Z"},
                {"id":"seven_day","label":"Weekly","usedPercent":42.5,"resetsAt":null}
              ]
            }},
            {"id":"two","family":"codex","label":"Backup","status":"disabled","usage":null}
          ],
          "currentAccountId":"one"
        }
        """)
        let usage = try #require(ZeroSubUsage(output))
        #expect(usage.currentAccountId == "one")
        #expect(usage.accounts.map(\.provider) == [.claude, .codex])
        #expect(usage.accounts.map(\.status) == [.limited, .disabled])
        #expect(usage.accounts.map(\.label) == ["Personal", "Backup"])
        #expect(usage.accounts[0].windows.map(\.usedPercent) == [100, 42.5])
        #expect(usage.accounts[0].windows[0].resetsAt == Date(timeIntervalSince1970: 1_796_374_800))
        #expect(usage.accounts[0].windows[1].resetsAt == nil)
        #expect(usage.accounts[1].windows.isEmpty)
        #expect(usage.accounts[0].readAt == nil)
        #expect(usage.accounts[0].modelLimits == nil)
        #expect(usage.accounts[0].liveAgentCount == nil)
        #expect(usage.accounts[0].resetEligible == nil)
        #expect(usage.bankedResets == nil)
    }

    @Test func rejectsFullStateAndOmitsUnsafeLabels() throws {
        let state = try JSONValue.parse("""
        {"accounts":[{"id":"one","family":"claude","label":"Personal","status":"ready","home":"/example"}]}
        """)
        #expect(ZeroSubUsage(state) == nil)

        let projection = try JSONValue.parse("""
        {"accounts":[{"id":"one","family":"claude","label":"fake@example.invalid","status":"ready","usage":null}],
         "currentAccountId":"missing"}
        """)
        let usage = try #require(ZeroSubUsage(projection))
        #expect(usage.accounts.first?.label == nil)
        #expect(usage.currentAccountId == nil)
    }

    @Test func ignoresFieldsTheClientDoesNotKnow() throws {
        // ZeroSub adds `resetBalanceHidden` when Claude hides an account's reset balance.
        let projection = try JSONValue.parse("""
        {"accounts":[{"id":"one","family":"claude","label":"Personal","status":"ready","resetBalanceHidden":true,
                      "usage":{"readAt":"2026-12-04T11:00:00Z","later":1,
                               "windows":[{"id":"seven_day","label":"Weekly","usedPercent":40,"resetsAt":null,"later":2}]}}]}
        """)
        let usage = try #require(ZeroSubUsage(projection))
        #expect(usage.accounts.first?.windows.first?.usedPercent == 40)
    }
}

extension ZeroSubUsageTests {
    private var now: Date { Date(timeIntervalSince1970: 1_796_374_800) }

    private func date(_ time: Date) -> JSONValue {
        .string(ISO8601DateFormatter().string(from: time))
    }

    private func window(_ id: String, _ used: Double, reset: Date, label: String = "Weekly") -> JSONValue {
        ["id": .string(id), "label": .string(label), "usedPercent": .number(used), "resetsAt": date(reset)]
    }

    private func account(_ id: String, family: String = "codex", status: String = "ready",
                         windows: [JSONValue], at: Date? = nil, limits: JSONValue = [:],
                         agents: Int = 0, eligible: Bool = false, expires: Date? = nil) -> JSONValue {
        var usage: [String: JSONValue] = ["windows": .array(windows)]
        if let at { usage["readAt"] = date(at) }
        return [
            "id": .string(id), "family": .string(family), "label": .string(id), "status": .string(status),
            "usage": .object(usage), "modelLimits": limits, "liveAgentCount": .number(Double(agents)),
            "resetEligible": .bool(eligible), "resetExpiresAt": expires.map(date) ?? .null,
        ]
    }

    private func usage(_ accounts: [JSONValue], family: String = "codex") throws -> ZeroSubUsage {
        try #require(ZeroSubUsage([
            "accounts": .array(accounts),
            "bankedResets": [["family": .string(family), "available": 3, "expiresAt": date(now.addingTimeInterval(3_600))]],
        ]))
    }

    @Test func fableWindowIsTheFableScopedWeeklyWindow() throws {
        let reset = now.addingTimeInterval(3_600)
        let result = try usage([
            account("with", family: "claude", windows: [
                window("seven_day", 50, reset: reset), window("weekly_fable", 80, reset: reset, label: "Weekly · Fable"),
            ], at: now),
            account("without", family: "claude", windows: [window("seven_day", 50, reset: reset)], at: now),
        ], family: "claude")
        let with = try #require(result.accounts.first { $0.id == "with" })
        let without = try #require(result.accounts.first { $0.id == "without" })
        #expect(with.fableWindow(now: now)?.usedPercent == 80)
        #expect(with.weeklyWindow(now: now)?.usedPercent == 50)
        #expect(without.fableWindow(now: now) == nil)
    }

    @Test func fableLimitLeavesOpusReadyAndKeepsBankedResets() throws {
        let reset = now.addingTimeInterval(3_600)
        let limits: JSONValue = ["fable": ["until": date(reset)]]
        let shared = [window("five_hour", 35, reset: reset, label: "5-hour"), window("seven_day", 50, reset: reset)]
        let result = try usage([
            account("work", family: "claude", windows: shared, at: now, limits: limits, agents: 2, eligible: true),
        ], family: "claude")
        let row = try #require(result.accounts.first)
        let pools = summarizeZeroSubPools(result, history: ZeroSubUsageHistory(), now: now)
        let fable = try #require(pools.first { $0.pool == .fable })
        let opus = try #require(pools.first { $0.pool == .opus })
        #expect(row.readAt == now)
        #expect(row.liveAgentCount == 2)
        #expect(row.resetEligible == true)
        #expect(row.hasFableSpentWithSharedQuota(now: now))
        #expect(fable.ready == 0)
        #expect(fable.percentLeft == 0)
        #expect(fable.projection == .runsOut(now))
        #expect(opus.ready == 1)
        #expect(opus.percentLeft == 50)
        #expect(opus.projection == .insufficientReadings)
        #expect(result.bankedResets?.first?.available == 3)
        #expect(result.bankedResets?.first?.expiresAt == reset)
        #expect(adviseZeroSubReset(result, pools: pools, now: now) == .keepForOpus)
    }

    @Test func projectsTheLastAccountToRunOutUsingItsTightestWindow() throws {
        let reset = now.addingTimeInterval(3_600)
        let earlier = now.addingTimeInterval(-600)
        func reading(_ first: Double, _ second: Double, at: Date) throws -> ZeroSubUsage {
            try usage([
                account("first", windows: [window("primary", first, reset: reset, label: "5-hour"),
                                           window("secondary", 10, reset: reset)], at: at),
                account("second", windows: [window("secondary", second, reset: reset)], at: at),
            ])
        }

        var history = ZeroSubUsageHistory()
        history.record(try reading(40, 50, at: earlier), now: earlier)
        let current = try reading(80, 70, at: now)
        history.record(current, now: now)
        let restored = try JSONDecoder().decode(ZeroSubUsageHistory.self, from: JSONEncoder().encode(history))
        let pool = try #require(summarizeZeroSubPools(current, history: restored, now: now).first)
        #expect(pool.ready == 2)
        #expect(pool.total == 2)
        #expect(pool.percentLeft == 25)
        #expect(pool.nextReset == reset)
        #expect(pool.projection == .runsOut(now.addingTimeInterval(900)))
    }

    @Test func ignoresRepeatedPollsAndDropsHistoryAtRolloverOrRefill() throws {
        let earlier = now.addingTimeInterval(-600)
        let reset = now.addingTimeInterval(3_600)
        func reading(_ used: Double, at: Date, reset: Date) throws -> ZeroSubUsage {
            try usage([account("one", windows: [window("primary", used, reset: reset)], at: at)])
        }
        func projection(_ usage: ZeroSubUsage, _ history: ZeroSubUsageHistory) -> ZeroSubUsageProjection? {
            summarizeZeroSubPools(usage, history: history, now: now).first?.projection
        }
        var history = ZeroSubUsageHistory()
        let first = try reading(40, at: earlier, reset: reset)
        history.record(first, now: earlier)
        history.record(first, now: now)
        #expect(projection(first, history) == .insufficientReadings)

        let steady = try reading(40, at: now, reset: reset)
        history.record(steady, now: now)
        #expect(projection(steady, history) == .holdsUntilReset)
        let pools = summarizeZeroSubPools(steady, history: history, now: now)
        #expect(adviseZeroSubReset(steady, pools: pools, now: now) == .noResetNeeded)

        let refill = try reading(0, at: now.addingTimeInterval(1), reset: reset)
        var refillHistory = history
        refillHistory.record(refill, now: now)
        #expect(projection(refill, refillHistory) == .insufficientReadings)
        let rollover = try reading(45, at: now.addingTimeInterval(1), reset: reset.addingTimeInterval(3_600))
        history.record(rollover, now: now)
        #expect(projection(rollover, history) == .insufficientReadings)
    }

    @Test func prefersEligibleAccountWithLiveAgentsAndSkipsExpiredResets() throws {
        let reset = now.addingTimeInterval(3_600)
        let result = try usage([
            account("expired", status: "limited", windows: [window("secondary", 100, reset: reset)],
                    agents: 9, eligible: true, expires: now),
            account("busy", status: "limited", windows: [window("secondary", 95, reset: reset)],
                    agents: 2, eligible: true, expires: reset),
            account("full", status: "limited", windows: [window("secondary", 100, reset: reset)],
                    agents: 1, eligible: true),
            account("disabled", status: "disabled", windows: [window("secondary", 99, reset: reset)]),
        ])
        let pools = summarizeZeroSubPools(result, history: ZeroSubUsageHistory(), now: now)
        #expect(pools.first?.projection == .runsOut(now))
        #expect(pools.first?.ready == 0)
        #expect(pools.first?.total == 4)
        #expect(adviseZeroSubReset(result, pools: pools, now: now) == .spend(accountID: "busy"))
        #expect(sortedZeroSubAccounts(result.accounts, now: now).map(\.id) == ["expired", "full", "busy", "disabled"])
    }

    @Test func keepsUnknownCapacityOutOfTheForecast() throws {
        let reset = now.addingTimeInterval(3_600)
        let result = try usage([
            account("full", status: "limited", windows: [window("secondary", 100, reset: reset)], eligible: true),
            account("unknown", windows: []),
        ])
        let pools = summarizeZeroSubPools(result, history: ZeroSubUsageHistory(), now: now)
        #expect(pools.first?.ready == 1)
        #expect(pools.first?.percentLeft == nil)
        #expect(pools.first?.projection == .insufficientReadings)
        #expect(adviseZeroSubReset(result, pools: pools, now: now) == .insufficientReadings)
    }

    @Test func windowWhoseResetHasPassedIsNotUsage() throws {
        let passed = now.addingTimeInterval(-3_600)
        let reset = now.addingTimeInterval(3_600)
        let result = try usage([
            account("rolled", family: "claude", windows: [
                window("five_hour", 100, reset: passed, label: "5-hour"), window("seven_day", 40, reset: reset),
                window("weekly_fable", 100, reset: now, label: "Weekly · Fable"),
            ], at: now),
            account("other", family: "claude", windows: [window("seven_day", 50, reset: reset)], at: now),
        ], family: "claude")
        let rolled = try #require(result.accounts.first { $0.id == "rolled" })
        #expect(rolled.currentWindows(now: now).map(\.id) == ["seven_day"])
        #expect(rolled.fiveHourWindow(now: now) == nil)
        #expect(rolled.fableWindow(now: now) == nil)
        #expect(rolled.weeklyWindow(now: now)?.usedPercent == 40)
        #expect(!rolled.hasFableSpentWithSharedQuota(now: now))
        // Neither account is full now, so the fuller current weekly window leads.
        #expect(sortedZeroSubAccounts(result.accounts, now: now).map(\.id) == ["other", "rolled"])

        let pools = summarizeZeroSubPools(result, history: ZeroSubUsageHistory(), now: now)
        let fable = try #require(pools.first { $0.pool == .fable })
        let opus = try #require(pools.first { $0.pool == .opus })
        #expect(fable.ready == 2)
        #expect(fable.percentLeft == nil)
        #expect(fable.nextReset == reset)
        #expect(opus.ready == 2)
        #expect(opus.percentLeft == 55)
    }

    @Test func signedOutAccountShowsNoUsageAndSortsLast() throws {
        // The plugin keeps sending a signed-out account's last reading: here three days old, Fable full,
        // with a weekly reset still ahead and a model limit it recorded before signing out.
        let old = now.addingTimeInterval(-3 * 86_400)
        let reset = now.addingTimeInterval(3_600)
        let limits: JSONValue = ["fable": ["until": date(reset)]]
        let result = try usage([
            account("mail", family: "claude", status: "signed_out", windows: [
                window("five_hour", 100, reset: reset, label: "5-hour"), window("seven_day", 60, reset: reset),
                window("weekly_fable", 100, reset: reset, label: "Weekly · Fable"),
            ], at: old, limits: limits),
            account("work", family: "claude", windows: [
                window("seven_day", 30, reset: reset), window("weekly_fable", 20, reset: reset, label: "Weekly · Fable"),
            ], at: now),
            account("off", family: "claude", status: "disabled", windows: [window("seven_day", 10, reset: reset)]),
        ], family: "claude")
        let mail = try #require(result.accounts.first { $0.id == "mail" })
        #expect(mail.readAt == old)
        #expect(mail.currentWindows(now: now).isEmpty)
        #expect(mail.fiveHourWindow(now: now) == nil)
        #expect(mail.weeklyWindow(now: now) == nil)
        #expect(mail.fableWindow(now: now) == nil)
        #expect(!mail.hasFableSpentWithSharedQuota(now: now))
        #expect(sortedZeroSubAccounts(result.accounts, now: now).map(\.id) == ["work", "off", "mail"])

        let pools = summarizeZeroSubPools(result, history: ZeroSubUsageHistory(), now: now)
        let fable = try #require(pools.first { $0.pool == .fable })
        #expect(fable.ready == 1)
        #expect(fable.total == 3)
        #expect(fable.percentLeft == 70)
    }
}
