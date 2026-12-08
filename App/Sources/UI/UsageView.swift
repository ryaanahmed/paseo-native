import SwiftUI
import PaseoKit

struct UsageView: View {
    @Environment(AppModel.self) private var model
    @State private var refresh = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                ForEach(model.zeroSubHosts) { host in
                    ZeroSubHostUsageView(host: host,
                                         agentId: model.usageAgent?.serverId == host.id ? model.usageAgent?.agentId : nil,
                                         refresh: refresh)
                }
            }
            .padding(24)
        }
        .navigationTitle("用量")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { refresh += 1 } label: { Label("刷新", systemImage: "arrow.clockwise") }
            }
        }
    }
}

private struct ZeroSubHostUsageView: View {
    let host: HostStore
    let agentId: String?
    let refresh: Int
    @State private var usage: ZeroSubUsage?
    @State private var unavailable = false
    @State private var lastRefresh = 0
    @State private var history = ZeroSubUsageHistory()

    private struct Request: Equatable {
        let refresh: Int
        let agentId: String?
    }

    private var historyKey: String { "zerosub.usage-history.v1." + host.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HostStatusDot(state: host.state)
                Text(host.label).font(.ui(.headline))
            }

            if let usage {
                if usage.accounts.isEmpty {
                    Text("没有用量数据").foregroundStyle(.secondary)
                } else {
                    ZeroSubUsageSummary(usage: usage, history: history, now: Date())
                }
            } else if unavailable {
                Text("ZeroSub 用量暂不可用").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        #if os(macOS)
        .zeroSubAccountActions(host: host, refresh: refresh) { await load(force: false) }
        #endif
        .task(id: Request(refresh: refresh, agentId: agentId)) {
            if let data = UserDefaults.standard.data(forKey: historyKey),
               let saved = try? JSONDecoder().decode(ZeroSubUsageHistory.self, from: data) {
                history = saved
            }
            await load(force: lastRefresh != refresh)
            guard !Task.isCancelled else { return }
            lastRefresh = refresh
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                await load(force: false)
            }
        }
    }

    private func load(force: Bool) async {
        do {
            let result = try await host.zeroSubUsage(agentId: agentId, refreshUsage: force)
            guard !Task.isCancelled else { return }
            var updated = history
            updated.record(result, now: Date())
            if updated != history, let data = try? JSONEncoder().encode(updated) {
                history = updated
                UserDefaults.standard.set(data, forKey: historyKey)
            }
            usage = result
            unavailable = false
        } catch {
            guard !Task.isCancelled else { return }
            usage = nil
            unavailable = true
        }
    }
}

private struct ZeroSubUsageSummary: View {
    let usage: ZeroSubUsage
    let history: ZeroSubUsageHistory
    let now: Date

    var body: some View {
        let pools = summarizeZeroSubPools(usage, history: history, now: now)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(pools) { pool in
                ZeroSubPoolRow(summary: pool, now: now)
            }

            if let advice = adviseZeroSubReset(usage, pools: pools, now: now) {
                Divider()
                resetAdvice(advice)
                if let balances = usage.bankedResets {
                    ForEach(balances) { balance in
                        bankedResets(balance)
                    }
                }
            }

            Divider()
            accounts
        }
        .font(.ui(.subheadline))
    }

    private var accounts: some View {
        let rows = sortedZeroSubAccounts(usage.accounts, now: now)
        let showLiveAgents = rows.contains { $0.liveAgentCount != nil }
        return ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    Text("账号")
                    Text("提供商")
                    Text("状态")
                    Text("5 小时")
                    Text("每周")
                    Text(verbatim: "Fable")
                    if showLiveAgents { Text("在线会话") }
                }
                .font(.ui(.caption).weight(.medium))
                .foregroundStyle(.secondary)

                ForEach(rows) { account in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(accountLabel(account))
                            if usage.currentAccountId == account.id {
                                Text("当前会话").font(.ui(.caption)).foregroundStyle(Theme.accent)
                            }
                            #if os(macOS)
                            ZeroSubDefaultCell(accountId: account.id, label: accountLabel(account),
                                               provider: providerName(account.provider), status: account.status)
                            #endif
                        }
                        .frame(minWidth: 96, alignment: .leading)

                        Text(verbatim: providerName(account.provider))
                        VStack(alignment: .leading, spacing: 2) {
                            // A signed-out account draws no usage, so its status is what the row says.
                            if account.status == .signedOut {
                                Text(status(account.status)).fontWeight(.medium).foregroundStyle(.orange)
                            } else {
                                Text(status(account.status))
                            }
                            if account.hasFableSpentWithSharedQuota(now: now) {
                                Text("Fable 已用尽，仍有共享额度")
                                    .font(.ui(.caption))
                                    .foregroundStyle(Theme.accent)
                            }
                            #if os(macOS)
                            if account.status == .signedOut {
                                ZeroSubSignInCell(accountId: account.id, provider: account.provider)
                            }
                            #endif
                        }
                        usageWindow(account.fiveHourWindow(now: now))
                        usageWindow(account.weeklyWindow(now: now))
                        // Only a Claude account has a Fable quota; another provider's cell says so.
                        if account.provider == .claude {
                            usageWindow(account.fableWindow(now: now))
                        } else {
                            Text(verbatim: "N/A").font(.ui(.caption)).foregroundStyle(.secondary)
                        }
                        if showLiveAgents {
                            Text(account.liveAgentCount?.formatted() ?? "—").monospacedDigit()
                        }
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func accountLabel(_ account: ZeroSubUsage.Account) -> String {
        let index = usage.accounts.firstIndex { $0.id == account.id } ?? 0
        return account.label ?? String(localized: "账号 \(index + 1)", bundle: AppBuild.resources)
    }

    private func status(_ status: ZeroSubUsage.Account.Status) -> LocalizedStringKey {
        switch status {
        case .ready: "可用"
        case .limited: "已达用量上限"
        case .disabled: "已停用"
        case .signedOut: "未登录"
        case .checking: "正在检查"
        }
    }

    @ViewBuilder private func usageWindow(_ window: ZeroSubUsage.Window?) -> some View {
        if let window {
            VStack(alignment: .leading, spacing: 2) {
                ProgressView(value: window.usedPercent, total: 100)
                    .accessibilityLabel(Text("\(Int(window.usedPercent.rounded()))% 已用"))
                Text("\(Int(window.usedPercent.rounded()))% 已用").monospacedDigit()
                if let reset = window.resetsAt {
                    Text("\(usageDate(reset)) 重置").foregroundStyle(.secondary)
                }
            }
            .font(.ui(.caption))
            .frame(minWidth: 116, alignment: .leading)
        } else {
            Text(verbatim: "—").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func resetAdvice(_ advice: ZeroSubResetAdvice) -> some View {
        switch advice {
        case let .spend(accountID):
            if let account = usage.accounts.first(where: { $0.id == accountID }) {
                let target = "\(providerName(account.provider)) · \(accountLabel(account))"
                if let count = account.liveAgentCount, count > 0 {
                    Text("建议重置 \(target) · 额度将用尽，\(count) 个在线会话")
                        .fontWeight(.medium)
                } else {
                    Text("建议重置 \(target) · 额度将用尽").fontWeight(.medium)
                }
            }
        case .noResetNeeded:
            Text("无需重置")
        case .keepForOpus:
            Text("暂不重置 Claude · Opus 仍有额度")
        case .noEligibleReset:
            Text("额度将用尽 · 当前没有可用的重置次数")
        case .insufficientReadings:
            Text("暂无法判断是否需要重置")
        }
    }

    @ViewBuilder private func bankedResets(_ balance: ZeroSubUsage.BankedResets) -> some View {
        let provider = providerName(balance.provider)
        if let expires = balance.expiresAt {
            Text("\(provider) 剩余 \(balance.available) 次重置 · 最近到期 \(usageDate(expires))")
                .font(.ui(.caption)).foregroundStyle(.secondary)
        } else {
            Text("\(provider) 剩余 \(balance.available) 次重置")
                .font(.ui(.caption)).foregroundStyle(.secondary)
        }
    }
}

private struct ZeroSubPoolRow: View {
    let summary: ZeroSubPoolSummary
    let now: Date

    private var title: LocalizedStringKey {
        switch summary.pool {
        case .fable: "Claude Fable"
        case .opus: "Claude 共享周额度（仅 Opus）"
        case .codex: "Codex"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).fontWeight(.medium)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { details }
                VStack(alignment: .leading, spacing: 2) { details }
            }
            .font(.ui(.caption))
            .monospacedDigit()
        }
    }

    @ViewBuilder private var details: some View {
        Text("\(summary.ready)/\(summary.total) 个账号可用")
        if let percent = summary.percentLeft {
            Text("剩余 \(Int(percent.rounded()))%")
        }
        if let reset = summary.nextReset {
            Text("\(usageDate(reset)) 重置")
        }
        switch summary.projection {
        case let .runsOut(at) where at <= now:
            Text("额度已用尽").foregroundStyle(.orange)
        case let .runsOut(at):
            Text("约 \(usageDate(at)) 用尽").foregroundStyle(.orange)
        case .holdsUntilReset:
            Text("可用至下次重置").foregroundStyle(.secondary)
        case .insufficientReadings:
            Text("读数暂不足").foregroundStyle(.secondary)
        }
    }
}

private func usageDate(_ date: Date) -> String {
    date.formatted(.dateTime.month().day().hour().minute())
}

private func providerName(_ provider: ZeroSubUsage.Account.Provider) -> String {
    provider == .claude ? "Claude" : "Codex"
}
