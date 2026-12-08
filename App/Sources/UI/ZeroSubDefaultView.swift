#if os(macOS)
import SwiftUI
import PaseoKit

/// An account's default mark, drawn under its name in the usage table: Default on the provider's default account,
/// a Make Default button on another signed-in account, then the change's confirmation, progress, outcome and failure.
struct ZeroSubDefaultCell: View {
    let accountId: String
    /// The account's name as the table shows it.
    let label: String
    let provider: String
    let status: ZeroSubUsage.Account.Status
    @Environment(ZeroSubDefaultModel.self) private var model: ZeroSubDefaultModel?
    @State private var confirming = false

    /// Wide enough for a sentence on two or three lines, so a long note does not widen the whole column.
    private static let noteWidth: CGFloat = 240

    var body: some View {
        if let model {
            content(model)
                .font(.ui(.caption))
                .controlSize(.small)
                .task(id: model.accountChange(accountId)) { await model.clearFinishedLater(accountId: accountId) }
                .onDisappear { model.dismiss(accountId: accountId) }
        }
    }

    @ViewBuilder private func content(_ model: ZeroSubDefaultModel) -> some View {
        let change = model.accountChange(accountId)
        VStack(alignment: .leading, spacing: 4) {
            if model.isDefault(accountId) {
                Text("Default").fontWeight(.medium).foregroundStyle(Theme.accent)
            } else if model.canMakeDefault(accountId, status: status), change == nil {
                Button("Make Default") { confirming = true }
                    .disabled(model.isWorking)
                    .help("New agents start on this account")
                    .popover(isPresented: $confirming, arrowEdge: .bottom) { confirmation(model) }
            }

            switch change?.phase {
            case .working:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Making default…").foregroundStyle(.secondary)
                }
            case .done(let summary):
                outcome(summary)
            case .failed(let message):
                Text(verbatim: message)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: Self.noteWidth, alignment: .leading)
                HStack(spacing: 8) {
                    if model.canMakeDefault(accountId, status: status) {
                        Button("Try Again") { confirming = true }
                            .popover(isPresented: $confirming, arrowEdge: .bottom) { confirmation(model) }
                    }
                    Button("Dismiss") { model.dismiss(accountId: accountId) }
                }
            case nil:
                EmptyView()
            }
        }
    }

    /// Asks once before the plugin moves running agents.
    private func confirmation(_ model: ZeroSubDefaultModel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Make \(label) the default \(provider) account?").font(.ui(.headline))
            Text("New agents start on it, and running agents that follow the default may be reopened on this account.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { confirming = false }
                    .keyboardShortcut(.cancelAction)
                Button("Make Default") {
                    confirming = false
                    Task { await model.makeDefault(accountId: accountId) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .font(.ui(.body))
        .padding(14)
        .frame(width: 320)
    }

    /// What the change did to running agents, each count on its own line.
    @ViewBuilder private func outcome(_ summary: ZeroSubReopenSummary) -> some View {
        if summary.reopened > 0 { Text("\(summary.reopened) agents moved").foregroundStyle(.secondary) }
        if summary.deferred > 0 { Text("\(summary.deferred) move after their current turn").foregroundStyle(.secondary) }
        if summary.pending > 0 { Text("\(summary.pending) still reloading").foregroundStyle(.secondary) }
        if summary.failed > 0 { Text("\(summary.failed) move on their next restart").foregroundStyle(.secondary) }
    }
}
#endif
