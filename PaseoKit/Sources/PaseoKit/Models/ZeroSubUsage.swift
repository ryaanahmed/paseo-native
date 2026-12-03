import Foundation

/// The display fields from ZeroSub's read-only usage RPC.
public struct ZeroSubUsage: Sendable {
    public struct Account: Sendable, Identifiable {
        public enum Provider: String, Sendable {
            case claude, codex
        }

        public enum Status: String, Sendable {
            case ready, limited, disabled, checking
            case signedOut = "signed_out"
        }

        public let id: String
        public let provider: Provider
        public let label: String?
        public let status: Status
        public let windows: [Window]
        public let readAt: Date?
        public let limitedUntil: Date?
        public let modelLimits: [String: Date]?
        public let liveAgentCount: Int?
        public let resetEligible: Bool?
        public let resetExpiresAt: Date?
    }

    public struct Window: Sendable, Identifiable {
        public let id: String
        public let label: String?
        public let usedPercent: Double
        public let resetsAt: Date?
    }

    public struct BankedResets: Sendable, Identifiable {
        public var id: String { provider.rawValue }
        public let provider: Account.Provider
        public let available: Int
        public let expiresAt: Date?
    }

    public let accounts: [Account]
    public let currentAccountId: String?
    public let bankedResets: [BankedResets]?

    init?(_ output: JSONValue) {
        // Require the usage projection so a full state response cannot become panel data.
        guard let fields = output.objectValue, fields.keys.allSatisfy({ ["accounts", "currentAccountId", "bankedResets"].contains($0) }),
              let rows = fields["accounts"]?.arrayValue else { return nil }

        var accounts: [Account] = []
        for row in rows {
            guard let account = row.objectValue,
                  account.keys.allSatisfy({
                      ["id", "family", "label", "status", "usage", "limitedUntil", "modelLimits",
                       "liveAgentCount", "resetEligible", "resetExpiresAt"].contains($0)
                  }),
                  let id = account["id"]?.stringValue,
                  let family = account["family"]?.stringValue.flatMap(Account.Provider.init(rawValue:)),
                  let status = account["status"]?.stringValue.flatMap(Account.Status.init(rawValue:))
            else { return nil }

            var windows: [Window] = []
            var readAt: Date?
            if let usage = account["usage"], usage != .null {
                guard let fields = usage.objectValue, fields.keys.allSatisfy({ ["windows", "readAt"].contains($0) }),
                      let rows = fields["windows"]?.arrayValue else { return nil }
                readAt = fields["readAt"]?.dateValue
                for row in rows {
                    guard let window = row.objectValue,
                          window.keys.allSatisfy({ ["id", "label", "usedPercent", "resetsAt"].contains($0) }),
                          let id = window["id"]?.stringValue,
                          let used = window["usedPercent"]?.doubleValue, (0...100).contains(used)
                    else { return nil }
                    windows.append(Window(id: id, label: Self.shortLabel(window["label"]),
                                          usedPercent: used, resetsAt: window["resetsAt"]?.dateValue))
                }
            }
            accounts.append(Account(id: id, provider: family, label: Self.shortLabel(account["label"]),
                                    status: status, windows: windows, readAt: readAt,
                                    limitedUntil: account["limitedUntil"]?.dateValue,
                                    modelLimits: account["modelLimits"]?.objectValue?.compactMapValues { $0["until"]?.dateValue },
                                    liveAgentCount: Self.count(account["liveAgentCount"]),
                                    resetEligible: account["resetEligible"]?.boolValue,
                                    resetExpiresAt: account["resetExpiresAt"]?.dateValue))
        }
        self.accounts = accounts
        bankedResets = fields["bankedResets"]?.arrayValue?.compactMap { row in
            guard let provider = row["family"]?.stringValue.flatMap(Account.Provider.init(rawValue:)),
                  let available = Self.count(row["available"]) else { return nil }
            return BankedResets(provider: provider, available: available, expiresAt: row["expiresAt"]?.dateValue)
        }
        let current = fields["currentAccountId"]?.stringValue
        currentAccountId = accounts.first { $0.id == current }?.id
    }

    private static func count(_ value: JSONValue?) -> Int? {
        guard let number = value?.doubleValue, let count = Int(exactly: number), count >= 0 else { return nil }
        return count
    }

    private static func shortLabel(_ value: JSONValue?) -> String? {
        guard let label = value?.stringValue?.trimmingCharacters(in: .whitespaces), !label.isEmpty,
              label.count <= 40, !label.contains(where: { "@/\\".contains($0) }),
              label.rangeOfCharacter(from: .controlCharacters) == nil
        else { return nil }
        return label
    }
}

extension DaemonConnection {
    public func zeroSubUsage(agentId: String? = nil, refreshUsage: Bool = false) async throws -> ZeroSubUsage {
        var input: [String: JSONValue] = ["refreshUsage": .bool(refreshUsage), "includeAdvice": .bool(true)]
        if let agentId { input["agentId"] = .string(agentId) }

        let response = try await request("plugin.rpc.invoke.request", [
            "pluginId": "zerosub",
            "method": "zerosub.usage",
            "input": .object(input),
        ], timeout: .seconds(refreshUsage ? 60 : 10))
        guard let output = response["payload"]?["output"], let usage = ZeroSubUsage(output) else {
            throw ZeroSubUsageError.invalidResponse
        }
        return usage
    }
}

private enum ZeroSubUsageError: Error {
    case invalidResponse
}
