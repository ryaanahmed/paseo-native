#if os(macOS)
import Foundation
import Observation
import PaseoKit

// Which account is each provider's default, and making another account the default from its row in the usage
// table. One store per host. The calls go through `ZeroSubDefaultClient`, which tests drive with a fake plugin; the
// view draws `defaultAccountIds` and `change` and sends intents.
//
// The usage reply does not carry the default, so the store reads the plugin's state when the table loads, when the
// host connects and after each change, and keeps only which accounts are the default. Making an account the default
// sends its id; the plugin reopens the agents that follow the default on it and answers with what it did. The store
// then reads the default again and counts the change finished, which reloads the table, whether the call succeeded
// or not: a call the daemon cut off after the plugin had already set the default still changed it.

@MainActor @Observable
final class ZeroSubDefaultModel {
    /// How long the row shows what a finished change did to running agents.
    nonisolated static let noteDuration: Duration = .seconds(8)

    struct Change: Equatable {
        enum Phase: Equatable {
            case working
            case done(ZeroSubReopenSummary)
            case failed(String)
        }

        let accountId: String
        var phase: Phase
    }

    /// Accounts that are their provider's default. Nil until the plugin's state has been read once.
    private(set) var defaultAccountIds: Set<String>?
    /// The one change the table shows: running, just finished, or failed.
    private(set) var change: Change?
    /// Counts finished changes. The usage table reads it and reloads on each change.
    private(set) var finishedCount = 0

    @ObservationIgnored private let makeClient: @MainActor () throws -> ZeroSubDefaultClient
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    /// Each read gets a number; an older read that answers after a newer one started is dropped.
    @ObservationIgnored private var readNumber = 0

    init(client: @escaping @MainActor () throws -> ZeroSubDefaultClient,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        makeClient = client
        self.sleep = sleep
    }

    convenience init(host: HostStore) {
        self.init(client: { try host.zeroSubDefaultClient() })
    }

    func isDefault(_ accountId: String) -> Bool {
        defaultAccountIds?.contains(accountId) == true
    }

    /// The change this account's row draws.
    func accountChange(_ accountId: String) -> Change? {
        change?.accountId == accountId ? change : nil
    }

    var isWorking: Bool { change?.phase == .working }

    /// The plugin makes a default only of a signed-in account that is not disabled. While the default is unknown no
    /// row offers it, since any row could be the default.
    func canMakeDefault(_ accountId: String, status: ZeroSubUsage.Account.Status) -> Bool {
        guard let defaultAccountIds, !defaultAccountIds.contains(accountId) else { return false }
        switch status {
        case .ready, .limited, .checking: return true
        case .signedOut, .disabled: return false
        }
    }

    // MARK: Intents

    /// Reads which accounts are the default. A failed read keeps what was known, so the marks do not flicker away
    /// while the host reconnects.
    func readDefaults() async {
        readNumber += 1
        let mine = readNumber
        guard let defaults = try? await makeClient().defaults(), mine == readNumber else { return }
        if defaultAccountIds != defaults.accountIds { defaultAccountIds = defaults.accountIds }
    }

    /// Makes the account its provider's default. Does nothing while another change runs: the plugin reopens agents
    /// for each one, and two at once would move them twice.
    func makeDefault(accountId: String) async {
        guard !isWorking else { return }
        change = Change(accountId: accountId, phase: .working)
        do {
            let summary = try await makeClient().makeDefault(accountId: accountId)
            change?.phase = .done(summary)
        } catch {
            change?.phase = .failed(ZeroSubSignInModel.describe(error))
        }
        await readDefaults()
        finishedCount += 1
    }

    /// Clears a finished or failed change from its row. A running one stays.
    func dismiss(accountId: String) {
        guard let current = accountChange(accountId), current.phase != .working else { return }
        change = nil
    }

    /// Clears the account's finished change after its row has shown it for a while. The row runs this from its task,
    /// so leaving the page stops the wait.
    func clearFinishedLater(accountId: String) async {
        guard let shown = accountChange(accountId), case .done = shown.phase else { return }
        do { try await sleep(Self.noteDuration) } catch { return }
        if change == shown { change = nil }
    }
}
#endif
