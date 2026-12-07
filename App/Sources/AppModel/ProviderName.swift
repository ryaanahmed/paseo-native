import Foundation
import PaseoKit

/// The provider's name as the client writes it next to a session's model, so sessions on different providers are
/// told apart by text: "Copilot · GPT-5".
enum ProviderName {
    /// The providers the client names itself, whatever label a host's provider list gives them.
    static let known: [String: String] = ["claude": "Claude", "codex": "Codex", "copilot": "Copilot"]

    /// A provider's display name from its id: a known provider's own name, else the label in the host's provider
    /// list (`providers` entries), else the id with a capital first letter. Never blank.
    static func display(_ id: String, entries: [JSONValue]) -> String {
        if let name = known[id] { return name }

        // Another provider names itself in the host's provider list.
        let entry = entries.first { $0["provider"]?.stringValue == id }
        if let label = entry?["label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }

        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return String(localized: "Unknown provider", bundle: AppBuild.resources) }
        return trimmed.prefix(1).uppercased() + trimmed.dropFirst()
    }

    /// "Copilot · GPT-5": the provider's name before the model; the name alone when there is no model.
    static func withModel(_ model: String?, provider: String, entries: [JSONValue]) -> String {
        let name = display(provider, entries: entries)
        guard let model, !model.isEmpty else { return name }
        return name + " · " + model
    }

    /// A provider subagent's context line with its parent session's provider first. The provider's own context
    /// ("general-purpose · Opus 5.5 · Medium · 250.4k tokens") carries the model; a row that falls back to the
    /// subagent's type has no model to name, and keeps its text.
    static func subagentDetail(_ sub: ProviderSubagent, provider: String, entries: [JSONValue]) -> String? {
        guard let subtitle = sub.subtitle else { return sub.detail }
        return withModel(subtitle, provider: provider, entries: entries)
    }
}
