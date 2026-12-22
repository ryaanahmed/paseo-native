import Foundation

public struct WorkshopInventory: Sendable, Equatable {
    public struct Item: Sendable, Equatable, Identifiable {
        public var id: String { path }
        public let path: String
        public let title: String
        public let status: String
        public let detail: String
        public let assignmentId: String?

        init(_ value: JSONValue, section: String) throws {
            guard let path = value["path"]?.stringValue, path.hasPrefix("StrengthArchitect-/docs/\(section)/"),
                  !path.split(separator: "/").contains(".."), !path.contains(where: { $0.isNewline }),
                  let title = value["title"]?.stringValue, !title.isEmpty,
                  let status = value["status"]?.stringValue, let detail = value["detail"]?.stringValue else {
                throw InboxError.invalidResponse("inventory")
            }
            self.path = path
            self.title = title
            self.status = status
            self.detail = detail
            assignmentId = value["assignmentId"]?.stringValue
        }
    }

    public let plans: [Item]
    public let issues: [Item]

    public init(_ value: JSONValue) throws {
        guard let plans = value["plans"]?.arrayValue, let issues = value["issues"]?.arrayValue else {
            throw InboxError.invalidResponse("inventory")
        }
        self.plans = try plans.map { try Item($0, section: "plans") }
        // Group once on load and preserve the source order within each status.
        let order = ["open": 0, "blocked": 1, "deferred": 2, "someday": 3]
        self.issues = try issues.map { try Item($0, section: "issues") }.sorted {
            order[$0.status, default: 4] < order[$1.status, default: 4]
        }
    }
}

extension InboxClient {
    public func inventory() async throws -> WorkshopInventory {
        try await WorkshopInventory(transport.invoke("inventory", [:], timeout: .seconds(30)))
    }
}
