#if os(macOS)
import SwiftUI
import PaseoKit

/// Gives one host's usage table its account stores: signing an account in and making one the default. Reads which
/// accounts are the default when the table loads, when it is refreshed and when the host connects, and reloads the
/// table each time a sign-in or a default change finishes.
struct ZeroSubAccountActionsScope: ViewModifier {
    @State private var signIn: ZeroSubSignInModel
    @State private var defaults: ZeroSubDefaultModel
    let host: HostStore
    let refresh: Int
    let reload: @MainActor @Sendable () async -> Void

    private struct DefaultsRead: Equatable {
        let refresh: Int
        let connected: Bool
    }

    private struct Finished: Equatable {
        let signIns: Int
        let defaultChanges: Int
    }

    init(host: HostStore, refresh: Int, reload: @escaping @MainActor @Sendable () async -> Void) {
        _signIn = State(initialValue: ZeroSubSignInModel(host: host))
        _defaults = State(initialValue: ZeroSubDefaultModel(host: host))
        self.host = host
        self.refresh = refresh
        self.reload = reload
    }

    func body(content: Content) -> some View {
        content
            .environment(signIn)
            .environment(defaults)
            .task(id: DefaultsRead(refresh: refresh, connected: host.state == .connected)) {
                await defaults.readDefaults()
            }
            .task(id: Finished(signIns: signIn.finishedCount, defaultChanges: defaults.finishedCount)) {
                guard signIn.finishedCount > 0 || defaults.finishedCount > 0 else { return }
                await reload()
            }
            .onDisappear { signIn.abandon() }
    }
}

extension View {
    func zeroSubAccountActions(host: HostStore, refresh: Int,
                               reload: @escaping @MainActor @Sendable () async -> Void) -> some View {
        modifier(ZeroSubAccountActionsScope(host: host, refresh: refresh, reload: reload))
    }
}
#endif
