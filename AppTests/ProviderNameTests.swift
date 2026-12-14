import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The provider's name comes before a session's model wherever the client shows the model, so a Copilot session is
/// told apart from a Claude or Codex one by its text.
@Suite @MainActor struct ProviderNameTests {
    /// A host's provider list as `get_providers_snapshot_response` sends it.
    static let entries: [JSONValue] = [
        ["provider": "copilot", "label": "GitHub Copilot", "models": [
            ["id": "gpt-5", "label": "GPT-5", "isDefault": true,
             "thinkingOptions": [["id": "high", "label": "High"]], "defaultThinkingOptionId": "high"],
            ["id": "claude-sonnet", "label": "Sonnet"],
        ]],
        ["provider": "opencode", "label": "OpenCode"],
        ["provider": "blank", "label": "  "],
    ]

    @Test func theThreeKnownProvidersHaveTheirOwnNames() {
        #expect(ProviderName.display("claude", entries: []) == "Claude")
        #expect(ProviderName.display("codex", entries: []) == "Codex")
        #expect(ProviderName.display("copilot", entries: []) == "Copilot")
        // A known provider keeps its name whatever label the host's list gives it.
        #expect(ProviderName.display("copilot", entries: Self.entries) == "Copilot")
    }

    @Test func anotherProviderTakesItsLabelFromTheHostsList() {
        #expect(ProviderName.display("opencode", entries: Self.entries) == "OpenCode")
    }

    @Test func aProviderWithNoLabelIsItsIdCapitalisedAndNeverBlank() {
        #expect(ProviderName.display("pi", entries: Self.entries) == "Pi")
        #expect(ProviderName.display("blank", entries: Self.entries) == "Blank")
        #expect(ProviderName.display("", entries: Self.entries) == String(localized: "Unknown provider", bundle: AppBuild.resources))
        #expect(!ProviderName.display("", entries: []).isEmpty)
    }

    @Test func theProviderComesBeforeTheModel() {
        #expect(ProviderName.withModel("gpt-5", provider: "copilot", entries: []) == "Copilot · gpt-5")
        #expect(ProviderName.withModel(nil, provider: "copilot", entries: []) == "Copilot")
        #expect(ProviderName.withModel("", provider: "codex", entries: []) == "Codex")
    }

    @Test func aCopilotSessionsModelPickerAndSummaryNameCopilot() {
        #expect(modelPickerTitle(Self.entries, provider: "copilot", selection: "claude-sonnet") == "Copilot · Sonnet")
        // No model chosen: the provider's default model.
        #expect(modelPickerTitle(Self.entries, provider: "copilot", selection: nil) == "Copilot · GPT-5")
        // The provider list has not arrived yet: the model's id.
        #expect(modelPickerTitle([], provider: "copilot", selection: "gpt-5") == "Copilot · gpt-5")
        // The folded settings button on a phone.
        #expect(composerSummary(Self.entries, "copilot", "gpt-5", nil) == "Copilot · GPT-5 · High")
    }

    @Test func aProviderSubagentsContextLineNamesItsParentsProvider() async throws {
        let host = SessionWorkerListTests.host("provider-name", label: "本机")
        host.setAgent(try #require(Agent(["id": "seat", "provider": "copilot", "cwd": "/test/project", "status": "running"])))
        host.providerSubagents["seat"] = [
            try #require(ProviderSubagent(["id": "with-context", "parentAgentId": "seat", "title": "Explore",
                                           "subtitle": "Explore · GPT-5 · 12k tokens"])),
            // A row with no provider context shows its type alone, which names no model.
            try #require(ProviderSubagent(["id": "type-only", "parentAgentId": "seat", "title": "Explore",
                                           "description": "Read the plan"])),
        ]
        let model = AppModel(testHosts: [host])

        let rows = await SessionWorkerList.make(model: model, serverId: host.id, parentIds: ["seat"])
        #expect(rows.active.providerSubagents.map(\.detail) == ["Copilot · Explore · GPT-5 · 12k tokens", "Explore"])
    }

    @Test func aCopilotChildWorkersRowLeadsWithCopilot() async throws {
        let host = SessionWorkerListTests.host("provider-name-child", label: "本机")
        host.setAgent(try #require(Agent(["id": "seat", "provider": "claude", "cwd": "/test/project", "status": "running"])))
        host.setAgent(try #require(Agent(["id": "worker", "provider": "copilot", "model": "gpt-5", "cwd": "/test/project",
                                          "status": "running", "labels": ["paseo.parent-agent-id": "seat"]])))
        let model = AppModel(testHosts: [host])

        let rows = await SessionWorkerList.make(model: model, serverId: host.id, parentIds: ["seat"])
        let running = String(localized: "运行中", bundle: AppBuild.resources)
        #expect(rows.active.children.map(\.detail) == ["Copilot · gpt-5 · " + running])
    }
}
