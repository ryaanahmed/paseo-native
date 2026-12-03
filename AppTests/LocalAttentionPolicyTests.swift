import Testing
@testable import PaseoKit
@testable import PaseoUI

@MainActor struct LocalAttentionPolicyTests {
    @Test(arguments: ["current", "other-conversation", "settings"])
    func completionsPostUnlessViewingThatSession(page: String) {
        let local = LocalAttentionPolicy.shouldPost(event(), isViewing: { page == "current" })
        #expect(local == (page != "current"))
    }

    @Test func daemonSelectedAnotherClientSuppressesLocalDelivery() {
        let local = LocalAttentionPolicy.shouldPost(event(shouldNotify: false), isViewing: { false })
        #expect(!local)
    }

    @Test(arguments: ["permission", "error"])
    func otherAttentionReasonsPost(reason: String) {
        let local = LocalAttentionPolicy.shouldPost(event(reason: reason), isViewing: { false })
        #expect(local)
    }

    private func event(reason: String = "finished", shouldNotify: Bool = true) -> AttentionEvent {
        AttentionEvent(serverId: "test-host", agentId: "test-agent", reason: reason, title: "test", body: "done",
                       shouldNotify: shouldNotify, shouldPush: false)
    }
}
