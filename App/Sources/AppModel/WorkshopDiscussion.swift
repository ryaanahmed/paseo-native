import Foundation
import PaseoKit

/// IDs from the daemon. An empty model means the user still needs to choose one.
struct WorkshopModelChoice: Equatable {
    var provider: String
    var model: String
    var thinking: String?

    static let initial = Self(provider: "claude", model: "claude-fable-5-2", thinking: "high")

    mutating func selectProvider(_ id: String) {
        guard id != provider else { return }
        self = Self(provider: id, model: "", thinking: nil)
    }

    mutating func selectModel(_ id: String, entries: [JSONValue]) {
        guard id != model || missing(in: entries) == .noReasoning else { return }
        model = id
        // Only an explicit model pick can replace the requested reasoning with the model's advertised default.
        thinking = selectedModel(in: entries)?["defaultThinkingOptionId"]?.stringValue
    }

    private func selectedModel(in entries: [JSONValue]) -> JSONValue? {
        guard !model.isEmpty, let entry = entries.first(where: { $0["provider"]?.stringValue == provider }),
              Self.available(entry) else { return nil }
        return entry["models"]?.arrayValue?.first { $0["id"]?.stringValue == model && Self.selectable($0) }
    }

    private static func available(_ entry: JSONValue) -> Bool {
        entry["enabled"]?.boolValue != false && entry["status"]?.stringValue == "ready"
    }

    private static func selectable(_ model: JSONValue) -> Bool {
        model["isSelectable"]?.boolValue != false && model["id"]?.stringValue?.isEmpty == false
    }

    static func providers(in entries: [JSONValue]) -> [String] {
        entries.compactMap { entry in
            guard available(entry), let id = entry["provider"]?.stringValue, !id.isEmpty,
                  entry["models"]?.arrayValue?.contains(where: selectable) == true else { return nil }
            return id
        }
    }

    enum Requirement: Equatable {
        case provider, model, thinking, noReasoning
    }

    /// The composer can display a provider default. Creation always needs an explicit, supported combination.
    func missing(in entries: [JSONValue]) -> Requirement? {
        guard Self.providers(in: entries).contains(provider) else { return .provider }
        guard let selected = selectedModel(in: entries) else { return .model }
        let options = selected["thinkingOptions"]?.arrayValue ?? []
        if options.isEmpty { return thinking == nil ? nil : .noReasoning }
        guard let thinking, !thinking.isEmpty, options.contains(where: { $0["id"]?.stringValue == thinking }) else {
            return .thinking
        }
        return nil
    }

    /// An empty first prompt leaves the chat idle. Check the daemon's actual choice before opening it.
    func launchMode(in entries: [JSONValue]) -> String? {
        let entry = entries.first { $0["provider"]?.stringValue == provider }
        return ComposerMenuOptions.defaultMode(entry)
    }

    func matches(_ agent: Agent, in workspace: Workspace, mode: String?, name: String) -> Bool {
        guard workspace.title == name, agent.title == name else { return false }
        if let mode, agent.currentModeId != mode { return false }
        guard !agent.id.isEmpty, agent.parentAgentId == nil, !agent.isBackground, agent.archivedAt == nil,
              agent.workspaceId == workspace.id, agent.cwd == workspace.directory,
              agent.provider == provider, agent.model == model else { return false }
        guard let thinking else { return true }
        return (agent.effectiveThinkingOptionId ?? agent.thinkingOptionId) == thinking
    }
}

enum WorkshopDiscussion {
    static func name(_ input: String) -> String? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...200).contains(name.utf16.count), !WorkerNaming.isWorkerTitle(name) else { return nil }
        return name
    }

    struct Root: Equatable {
        let projectId: String
        let directory: String

        init?(_ workspace: Workspace) {
            guard !workspace.isBackground, workspace.kind != "worktree", !workspace.projectId.isEmpty,
                  workspace.directory == workspace.projectRootPath,
                  workspace.directory.hasSuffix("/strengtharchitect") else { return nil }
            projectId = workspace.projectId
            directory = workspace.directory
        }

        var source: JSONValue {
            ["kind": "directory", "path": .string(directory), "projectId": .string(projectId)]
        }
    }

    /// Each chat can have its own workspace in the same checkout.
    static func workspace(in workspaces: [String: Workspace], seatProjects: Set<String>) -> Root? {
        var root: Root?
        for workspace in workspaces.values {
            guard let candidate = Root(workspace),
                  seatProjects.isEmpty || seatProjects.contains(candidate.projectId) else { continue }
            if let root, root != candidate { return nil }
            root = candidate
        }
        return root
    }
}
