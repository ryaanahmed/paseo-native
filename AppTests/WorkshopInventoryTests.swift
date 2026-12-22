import Testing
@testable import PaseoKit
@testable import PaseoUI

@MainActor @Suite struct WorkshopInventoryTests {
    @Test func browsingAndSearchingNeverStartAPlanOrSendMail() async throws {
        let plugin = FakeInboxPlugin(["inventory": [
            "plans": [["title":"Schedule", "status":"unknown", "path":"StrengthArchitect-/docs/plans/schedule.md",
                       "detail":"Design only", "assignmentId":"schedule"]],
            "issues": [["title":"Check sets", "status":"blocked", "path":"StrengthArchitect-/docs/issues/sets.md",
                        "detail":"Depends on schedule"]]
        ]])
        let inventory = WorkshopInventoryModel()
        await inventory.load(InboxClient(transport: plugin))
        #expect(inventory.error == nil)
        #expect(inventory.rows.first?.assignmentId == "schedule")
        inventory.search = "blocked"
        #expect(inventory.rows.isEmpty)
        inventory.section = .issues
        let item = try #require(inventory.rows.first)
        #expect(item.title == "Check sets")
        #expect(item.discussionRequest.contains(item.path))
        #expect(!item.discussionRequest.contains(item.detail))
        let picker = WorkshopDiscussionModel(source: item)
        #expect(picker.start == nil)
        #expect(picker.target == nil)
        #expect(picker.choice == .initial)
        #expect(await plugin.calls.map(\.method) == ["inventory"])
    }

    @Test func aMalformedInventoryCannotProvideAnOutsideSource() {
        #expect(throws: InboxError.invalidResponse("inventory")) {
            try WorkshopInventory(["plans": [], "issues": [
                ["title":"Outside", "status":"open", "path":"StrengthArchitect-/docs/issues/../../file", "detail":""]
            ]])
        }
    }
}
