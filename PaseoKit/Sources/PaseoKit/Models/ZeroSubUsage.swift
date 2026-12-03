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
    }

    public struct Window: Sendable, Identifiable {
        public let id: String
        public let label: String?
        public let usedPercent: Double
        public let resetsAt: Date?
    }

    public let accounts: [Account]
    public let currentAccountId: String?

    init?(_ output: JSONValue) {
        // Require the usage projection so a full state response cannot become panel data.
        guard let fields = output.objectValue, fields.keys.allSatisfy({ ["accounts", "currentAccountId"].contains($0) }),
              let rows = fields["accounts"]?.arrayValue else { return nil }

        var accounts: [Account] = []
        for row in rows {
            guard let account = row.objectValue,
                  account.keys.allSatisfy({ ["id", "family", "label", "status", "usage"].contains($0) }),
                  let id = account["id"]?.stringValue,
                  let family = account["family"]?.stringValue.flatMap(Account.Provider.init(rawValue:)),
                  let status = account["status"]?.stringValue.flatMap(Account.Status.init(rawValue:))
            else { return nil }

            var windows: [Window] = []
            if let usage = account["usage"], usage != .null {
                guard let fields = usage.objectValue, fields.count == 1,
                      let rows = fields["windows"]?.arrayValue else { return nil }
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
                                    status: status, windows: windows))
        }
        self.accounts = accounts
        let current = fields["currentAccountId"]?.stringValue
        currentAccountId = accounts.first { $0.id == current }?.id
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
        var input: [String: JSONValue] = ["refreshUsage": .bool(refreshUsage)]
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
