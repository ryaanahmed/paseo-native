#if os(macOS)
import AppKit
import SwiftUI
import PaseoKit

/// Gives one host's usage table its sign-in store, and reloads the table each time a sign-in finishes.
struct ZeroSubSignInScope: ViewModifier {
    @State private var model: ZeroSubSignInModel
    let reload: @MainActor @Sendable () async -> Void

    init(host: HostStore, reload: @escaping @MainActor @Sendable () async -> Void) {
        _model = State(initialValue: ZeroSubSignInModel(host: host))
        self.reload = reload
    }

    func body(content: Content) -> some View {
        content
            .environment(model)
            .task(id: model.finishedCount) {
                guard model.finishedCount > 0 else { return }
                await reload()
            }
            .onDisappear { model.abandon() }
    }
}

extension View {
    func zeroSubSignIn(host: HostStore, reload: @escaping @MainActor @Sendable () async -> Void) -> some View {
        modifier(ZeroSubSignInScope(host: host, reload: reload))
    }
}

/// A signed-out account's sign-in, drawn under its status in the usage table: the Sign in button, then the
/// sign-in's progress, the code to paste or type, its failure, and Cancel.
struct ZeroSubSignInCell: View {
    let accountId: String
    let provider: ZeroSubUsage.Account.Provider
    @Environment(ZeroSubSignInModel.self) private var model: ZeroSubSignInModel?
    @State private var code = ""

    /// Wide enough for a sentence on two or three lines, so a long note does not widen the whole column.
    private static let noteWidth: CGFloat = 240

    var body: some View {
        if let model {
            content(model)
                .font(.ui(.caption))
                .controlSize(.small)
                .task(id: model.followedLogin(for: accountId)) {
                    guard model.followedLogin(for: accountId) != nil else { return }
                    await model.follow()
                }
                .onDisappear { model.dismiss(accountId: accountId) }
        }
    }

    @ViewBuilder private func content(_ model: ZeroSubSignInModel) -> some View {
        if let signIn = model.accountSignIn(accountId) {
            VStack(alignment: .leading, spacing: 4) {
                switch signIn.phase {
                case .starting:
                    progress("Preparing sign-in…", model: model)
                case .waiting(let route):
                    waiting(route, signIn: signIn, model: model)
                case .verifying:
                    progress("Checking the account…", model: model)
                case .done:
                    Label("Signed in", systemImage: "checkmark.circle").foregroundStyle(.green)
                case .failed(let message):
                    pluginNote(message).foregroundStyle(.red)
                    HStack(spacing: 8) {
                        Button("Try Again") { Task { await model.start(accountId: accountId, provider: provider) } }
                        Button("Dismiss") { model.dismiss(accountId: accountId) }
                    }
                }
            }
        } else {
            Button("Sign In") {
                code = ""
                Task { await model.start(accountId: accountId, provider: provider) }
            }
            .help("Sign this account in again")
        }
    }

    private func progress(_ label: LocalizedStringKey, model: ZeroSubSignInModel) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text(label).foregroundStyle(.secondary)
            Button("Cancel") { Task { await model.cancel() } }
        }
    }

    @ViewBuilder private func waiting(_ route: ZeroSubSignInModel.SignIn.Route, signIn: ZeroSubSignInModel.SignIn,
                                      model: ZeroSubSignInModel) -> some View {
        switch route {
        case .browser:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                note("Finish signing in in your browser. This continues by itself.").foregroundStyle(.secondary)
            }
        case .pasteCode:
            note("Sign in on the page that opened, then paste the code it shows.").foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField("Code", text: $code)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .onSubmit { Task { await model.submitCode(code) } }
                Button("Continue") { Task { await model.submitCode(code) } }
                    .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || signIn.submittingCode)
                if signIn.submittingCode { ProgressView().controlSize(.mini) }
            }
            if let error = signIn.codeError { pluginNote(error).foregroundStyle(.red) }
        case .deviceCode(_, let userCode):
            note("Enter this code on the page that opened:").foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(verbatim: userCode).font(.ui(.body).monospaced()).textSelection(.enabled)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(userCode, forType: .string)
                }
            }
        }
        if let message = signIn.message { pluginNote(message).foregroundStyle(.secondary) }
        HStack(spacing: 8) {
            Button("Open Sign-in Page") { model.openPage() }
            if signIn.canUseCode {
                Button("Use a Code Instead") { Task { await model.useCode() } }
                    .help("For a sign-in finished on another device")
            }
            Button("Cancel") { Task { await model.cancel() } }
        }
    }

    private func note(_ key: LocalizedStringKey) -> some View {
        Text(key).fixedSize(horizontal: false, vertical: true).frame(width: Self.noteWidth, alignment: .leading)
    }

    /// The plugin's own words, shown as they arrive.
    private func pluginNote(_ text: String) -> some View {
        Text(verbatim: text).fixedSize(horizontal: false, vertical: true).frame(width: Self.noteWidth, alignment: .leading)
    }
}
#endif
