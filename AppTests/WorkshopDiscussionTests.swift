import Testing
@testable import PaseoKit
@testable import PaseoUI

struct WorkshopDiscussionTests {
    private let entries: [JSONValue] = [
        ["provider": "claude", "status": "ready", "models": [
            ["id": "other", "isDefault": true, "thinkingOptions": [["id": "low"]], "defaultThinkingOptionId": "low"],
            ["id": "claude-fable-5-2", "thinkingOptions": [["id": "medium"], ["id": "high"]], "defaultThinkingOptionId": "medium"],
            ["id": "retired", "isSelectable": false]
        ]],
        ["provider": "codex", "status": "ready", "models": [
            ["id": "gpt-6.3-astra", "thinkingOptions": [["id": "high"]], "defaultThinkingOptionId": "high"]
        ]],
        ["provider": "custom", "status": "ready", "models": [["id": "simple"], ["id": "deep", "thinkingOptions": [["id": "max"]]]]],
        ["provider": "disabled", "status": "ready", "enabled": false, "models": [["id": "simple"]]],
        ["provider": "loading", "status": "loading", "models": [["id": "simple"]]],
        ["provider": "offline", "status": "unavailable", "models": [["id": "simple"]]],
        ["provider": "empty", "status": "ready", "models": [["id": "old", "isSelectable": false]]]
    ]

    @MainActor @Test func noInboxHostLeavesCreationDisabled() async {
        let app = AppModel(testHosts: [])
        let discussion = WorkshopDiscussionModel()
        await discussion.load(app)
        #expect(!discussion.loading)
        #expect(discussion.error != nil)
        #expect(!discussion.canOpen)
        let opened = await discussion.open(app)
        #expect(!opened)
        #expect(app.destination == nil)
    }

    @Test func startsWithFableHighEvenWhenTheCatalogDefaultsDiffer() {
        var choice = WorkshopModelChoice.initial
        choice.selectModel(choice.model, entries: entries)
        #expect(choice == WorkshopModelChoice(provider: "claude", model: "claude-fable-5-2", thinking: "high"))
        #expect(choice.missing(in: entries) == nil)
        #expect(WorkshopModelChoice.providers(in: entries) == ["claude", "codex", "custom"])
    }

    @Test func canExplicitlyChooseAstraInstead() {
        var choice = WorkshopModelChoice.initial
        choice.selectProvider("codex")
        choice.selectModel("gpt-6.3-astra", entries: entries)
        #expect(choice == WorkshopModelChoice(provider: "codex", model: "gpt-6.3-astra", thinking: "high"))
        #expect(choice.missing(in: entries) == nil)
    }

    @Test func aChangedCatalogCannotDowngradeTheChoice() {
        let choice = WorkshopModelChoice.initial
        #expect(choice.missing(in: []) == .provider)
        #expect(choice.missing(in: [
            ["provider": "claude", "status": "ready", "models": [["id": "other", "isDefault": true]]]
        ]) == .model)
        #expect(choice.missing(in: [
            ["provider": "claude", "status": "ready", "models": [
                ["id": "claude-fable-5-2", "thinkingOptions": [["id": "low"]], "defaultThinkingOptionId": "low"]
            ]]
        ]) == .thinking)
        let basic: [JSONValue] = [
            ["provider": "claude", "status": "ready", "models": [["id": "claude-fable-5-2"]]]
        ]
        #expect(choice.missing(in: basic) == .noReasoning)
        var confirmed = choice
        confirmed.selectModel(choice.model, entries: basic)
        #expect(confirmed.missing(in: basic) == nil)
        #expect(confirmed.thinking == nil)
    }

    @Test func changingModelDropsThePreviousReasoningAndChecksSelectability() {
        var choice = WorkshopModelChoice.initial
        choice.selectModel("retired", entries: entries)
        #expect(choice.missing(in: entries) == .model)
        choice.selectModel("other", entries: entries)
        #expect(choice.thinking == "low")
        #expect(choice.missing(in: entries) == nil)
        choice.thinking = "high"
        #expect(choice.missing(in: entries) == .thinking)
    }

    @Test func aNewProviderRequiresItsOwnModelAndOnlySupportedReasoning() {
        var choice = WorkshopModelChoice.initial
        choice.selectProvider("custom")
        #expect(choice.missing(in: entries) == .model)
        choice.selectModel("deep", entries: entries)
        #expect(choice.missing(in: entries) == .thinking)
        choice.thinking = "max"
        #expect(choice.missing(in: entries) == nil)
        choice.selectModel("simple", entries: entries)
        #expect(choice.thinking == nil)
        #expect(choice.missing(in: entries) == nil)
    }

    private let root = Workspace(["id": "root", "title": "Plan", "projectId": "sa", "workspaceKind": "local_checkout",
                                  "projectRootPath": "/dev/strengtharchitect"])!

    @Test func onlyTheUnambiguousForegroundProjectRootCanOwnAPlan() {
        var workspaces = [
            "lane": Workspace(["id": "lane", "projectId": "sa", "projectRootPath": "/dev/strengtharchitect",
                               "workspaceDirectory": "/dev/strengtharchitect/runs/lane"])!,
            "worker": Workspace(["id": "worker", "projectId": "sa", "projectRootPath": "/dev/strengtharchitect", "background": true])!,
            "other": Workspace(["id": "other", "projectRootPath": "/dev/StrengthArchitect-"])!
        ]
        #expect(WorkshopDiscussion.workspace(in: workspaces, seatProjects: []) == nil)
        workspaces[root.id] = root
        #expect(WorkshopDiscussion.workspace(in: workspaces, seatProjects: []) == WorkshopDiscussion.Root(root))
        #expect(WorkshopDiscussion.workspace(in: workspaces, seatProjects: ["another"]) == nil)
        workspaces["copy"] = Workspace(["id": "copy", "projectId": "copy", "projectRootPath": "/other/strengtharchitect"])
        #expect(WorkshopDiscussion.workspace(in: workspaces, seatProjects: []) == nil)
        #expect(WorkshopDiscussion.workspace(in: workspaces, seatProjects: ["sa"]) == WorkshopDiscussion.Root(root))
    }

    @Test func separateChatsInOneCheckoutResolveToOneDiscussionRoot() throws {
        var chats: [String: Workspace] = [:]
        for index in 0..<8 {
            let id = "chat-\(index)"
            chats[id] = Workspace(["id": .string(id), "projectId": "sa", "workspaceKind": "local_checkout",
                                   "projectRootPath": "/dev/strengtharchitect", "workspaceDirectory": "/dev/strengtharchitect"])
        }
        let selected = try #require(WorkshopDiscussion.workspace(in: chats, seatProjects: ["sa"]))
        #expect(selected.source == ["kind": "directory", "path": "/dev/strengtharchitect", "projectId": "sa"])
        #expect(WorkshopDiscussion.workspace(in: chats, seatProjects: []) == selected)

        chats["other"] = Workspace(["id": "other", "projectId": "other", "projectRootPath": "/dev/strengtharchitect"])
        #expect(WorkshopDiscussion.workspace(in: chats, seatProjects: []) == nil)
        #expect(WorkshopDiscussion.workspace(in: chats, seatProjects: ["sa"]) == selected)
        chats["copy"] = Workspace(["id": "copy", "projectId": "sa", "projectRootPath": "/copy/strengtharchitect"])
        #expect(WorkshopDiscussion.workspace(in: chats, seatProjects: ["sa"]) == nil)
    }

    @MainActor @Test func discussionSubjectUsesTheDaemonTitleLimit() {
        let discussion = WorkshopDiscussionModel()
        for invalid in ["", "  \n", " sa-worker:test", "bl-worker:test", String(repeating: "😀", count: 101)] {
            discussion.subject = invalid
            #expect(discussion.name == nil)
        }
        discussion.subject = "  Accessory pool design\n"
        #expect(discussion.name == "Accessory pool design")
        let limit = String(repeating: "😀", count: 100)
        #expect(WorkshopDiscussion.name(limit) == limit)
    }

    @MainActor @Test func dedicatedStartsUseTheParkedNameOrInventoryTitle() throws {
        let target = try #require(SeatRecord(["seat": "Pilot", "agentId": .null, "assignmentId": "pilot",
                                             "generation": .number(1), "assignmentState": "paused",
                                             "plans": [["root": "docs/plans/pilot"]]]))
        let parked = WorkshopDiscussionModel(target: target)
        parked.subject = "Ignored"
        #expect(parked.name == "Pilot")
        let inventory = try WorkshopInventory(["plans": [], "issues": [
            ["title": "Check sets", "status": "open", "path": "StrengthArchitect-/docs/issues/sets.md", "detail": ""]
        ]])
        let discussion = WorkshopDiscussionModel(source: try #require(inventory.issues.first))
        discussion.subject = "Ignored"
        #expect(discussion.name == "Check sets")
    }

    @Test func aCreatedSessionMustBeTopLevelAndHonorTheRequestedSettings() {
        let choice = WorkshopModelChoice.initial
        let fields: [String: JSONValue] = [
            "id": "new", "title": "Plan", "provider": "claude", "model": "claude-fable-5-2", "thinkingOptionId": "high",
            "workspaceId": "root", "cwd": "/dev/strengtharchitect", "currentModeId": "bypassPermissions"
        ]
        let mode = choice.launchMode(in: [["provider": "claude", "modes": [["id":"auto"], ["id":"bypassPermissions"]]]])
        #expect(mode == "bypassPermissions")
        #expect(choice.launchMode(in: entries) == nil)
        #expect(choice.matches(Agent(.object(fields))!, in: root, mode: mode, name: "Plan"))
        let renamed = Workspace(["id": "root", "title": "Other", "projectRootPath": "/dev/strengtharchitect"])!
        #expect(!choice.matches(Agent(.object(fields))!, in: renamed, mode: mode, name: "Plan"))
        let changes: [String: JSONValue] = [
            "title": "Other", "currentModeId": "auto", "labels": ["paseo.parent-agent-id": "parent"], "background": true, "workspaceId": "lane",
            "cwd": "/other", "model": "other", "provider": "custom", "effectiveThinkingOptionId": "low"
        ]
        for (key, value) in changes {
            var changed = fields
            changed[key] = value
            #expect(!choice.matches(Agent(.object(changed))!, in: root, mode: mode, name: "Plan"))
        }
    }
}
