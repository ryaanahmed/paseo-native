import Foundation

// ZeroSub's default account: the account of each provider that new agents start on and that agents without an
// account of their own follow. The usage reply does not say which account is the default, so the client reads it
// from the plugin's state. Making another account the default reopens the agents that follow the default on it,
// and the plugin answers with what it did to them. Each record decodes only the members the client draws.

extension ZeroSubPlugin.Method {
    static let accountsDefault = "zerosub.accounts.default"
}

extension ZeroSubPlugin {
    /// Making an account the default reopens the agents that follow it before the plugin answers. The daemon ends a
    /// plugin call after 30 seconds; waiting a little longer lets the daemon's own error arrive instead of ours.
    static let defaultTimeout: Duration = .seconds(40)
}

/// Which accounts are their provider's default, from the plugin's state.
public struct ZeroSubDefaults: Sendable, Equatable {
    /// One account per provider, or none for a provider with no account.
    public let accountIds: Set<String>

    public init(accountIds: Set<String>) { self.accountIds = accountIds }

    /// Reads `accounts[].id` and `accounts[].isDefault` and nothing else. A row without both is not a default.
    public init?(_ value: JSONValue) {
        guard let rows = value.objectValue?["accounts"]?.arrayValue else { return nil }
        var ids: Set<String> = []
        for row in rows {
            guard row["isDefault"]?.boolValue == true, let id = row["id"]?.stringValue else { continue }
            ids.insert(id)
        }
        accountIds = ids
    }
}

/// What making an account the default did to the running agents that follow the default.
public struct ZeroSubReopenSummary: Sendable, Equatable {
    /// Reopened on the new default.
    public let reopened: Int
    /// Busy; they move when their current turn ends.
    public let deferred: Int
    /// Their reload still runs; each one's timeline notes the outcome.
    public let pending: Int
    /// Could not be reopened now; they move the next time their session starts.
    public let failed: Int

    public init(reopened: Int = 0, deferred: Int = 0, pending: Int = 0, failed: Int = 0) {
        self.reopened = reopened
        self.deferred = deferred
        self.pending = pending
        self.failed = failed
    }

    /// Counts the agent lists. A list the plugin leaves out counts none.
    public init?(_ value: JSONValue) {
        guard let fields = value.objectValue else { return nil }
        self.init(reopened: fields["reopened"]?.arrayValue?.count ?? 0,
                  deferred: fields["deferred"]?.arrayValue?.count ?? 0,
                  pending: fields["pending"]?.arrayValue?.count ?? 0,
                  failed: fields["failed"]?.arrayValue?.count ?? 0)
    }

    public var isEmpty: Bool { reopened == 0 && deferred == 0 && pending == 0 && failed == 0 }
}

/// The plugin's default-account calls, decoded. Uses the sign-in's transport.
public struct ZeroSubDefaultClient: Sendable {
    let transport: any ZeroSubTransport

    public init(transport: any ZeroSubTransport) { self.transport = transport }

    /// Reads which accounts are the default, without asking the plugin to refresh usage.
    public func defaults() async throws -> ZeroSubDefaults {
        let method = ZeroSubPlugin.Method.state
        let output = try await transport.invoke(method, [:], timeout: ZeroSubPlugin.callTimeout)
        guard let defaults = ZeroSubDefaults(output) else { throw ZeroSubSignInError.invalidResponse(method) }
        return defaults
    }

    /// Makes the account its provider's default. The plugin refuses a signed-out or disabled account in its own words.
    public func makeDefault(accountId: String) async throws -> ZeroSubReopenSummary {
        let method = ZeroSubPlugin.Method.accountsDefault
        let output = try await transport.invoke(method, ["accountId": .string(accountId)], timeout: ZeroSubPlugin.defaultTimeout)
        guard let summary = ZeroSubReopenSummary(output) else { throw ZeroSubSignInError.invalidResponse(method) }
        return summary
    }
}

extension HostStore {
    public func zeroSubDefaultClient() throws -> ZeroSubDefaultClient {
        ZeroSubDefaultClient(transport: DaemonZeroSubTransport(connection: try conn()))
    }
}
