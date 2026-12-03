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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HostStatusDot(state: host.state)
                Text(host.label).font(.headline)
            }

            if let usage {
                if usage.accounts.isEmpty {
                    Text("没有用量数据").foregroundStyle(.secondary)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 14, alignment: .top)],
                              alignment: .leading, spacing: 14) {
                        ForEach(Array(usage.accounts.enumerated()), id: \.element.id) { index, account in
                            ZeroSubAccountCard(account: account, number: index + 1,
                                               isCurrent: usage.currentAccountId == account.id)
                        }
                    }
                }
            } else if unavailable {
                Text("ZeroSub 用量暂不可用").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: refresh) {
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
            usage = result
            unavailable = false
        } catch {
            guard !Task.isCancelled else { return }
            usage = nil
            unavailable = true
        }
    }
}

private struct ZeroSubAccountCard: View {
    let account: ZeroSubUsage.Account
    let number: Int
    let isCurrent: Bool

    private var status: LocalizedStringKey {
        switch account.status {
        case .ready: "可用"
        case .limited: "已达用量上限"
        case .disabled: "已停用"
        case .signedOut: "未登录"
        case .checking: "正在检查"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: account.provider == .claude ? "Claude" : "ChatGPT").font(.headline)
                Spacer()
                if isCurrent {
                    Text("当前会话").foregroundStyle(Theme.accent).font(.caption)
                }
            }
            HStack {
                Text(account.label ?? String(localized: "账号 \(number)", bundle: AppBuild.resources))
                Spacer()
                Text(status).foregroundStyle(.secondary)
            }
            .font(.subheadline)

            if account.windows.isEmpty {
                Text("没有用量数据").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(account.windows) { window in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(window.label ?? String(localized: "用量窗口", bundle: AppBuild.resources))
                        Spacer()
                        Text("\(Int(window.usedPercent.rounded()))% 已用").monospacedDigit()
                    }
                    .font(.subheadline)
                    ProgressView(value: window.usedPercent, total: 100)
                    if let resetsAt = window.resetsAt {
                        Text("\(resetsAt.formatted(.dateTime.month().day().hour().minute())) 重置")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(16)
        .background(Theme.surface1, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.borderAccent))
    }
}
