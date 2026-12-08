import SwiftUI
import Testing
import UIKit
@testable import PaseoKit
@testable import PaseoUI

/// The phone at launch: the first screen is the inbox, which keeps its place when the list arrives, and the only
/// notifications it shows are the inbox's.
@Suite(.serialized) @MainActor struct MobileLaunchTests {
    @Test func theFirstScreenIsTheInboxBeforeAndAfterItsListArrives() async throws {
        let model = AppModel()
        #expect(model.destination == .inbox)
        #expect(model.inboxPage == .waiting)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        let controller = UIHostingController(rootView: RootView().environment(model))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()

        // Before any host is read: the inbox page, not the session list or a new-chat prompt.
        try await waitForLayout(controller.view) { Self.inboxTitles.contains(self.navigationTitle(in: controller.view) ?? "") }

        await model.inbox.refresh(target: "fixture", client: InboxClient(transport: LaunchInboxPlugin()))
        #expect(model.inboxPage == .inbox)
        try await waitForLayout(controller.view) { self.containsScrollView(controller.view) }
        #expect(Self.inboxTitles.contains(navigationTitle(in: controller.view) ?? ""))
    }

    @Test func onlyTheInboxNotifies() {
        #expect(NotificationFilter.shows(.inbox))
        #expect(!NotificationFilter.shows(.session))
        #expect(!NotificationFilter.shows(.actionFailure))
        #expect(!NotificationFilter.shows(.test))
    }

    /// The inbox's title in the source language and in the language the tests run in.
    private static let inboxTitles: Set<String> = ["Inbox", "收件箱"]

    private func waitForLayout(_ view: UIView, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            view.layoutIfNeeded()
        }
        try #require(ready())
    }

    private func navigationTitle(in view: UIView) -> String? {
        if let bar = view as? UINavigationBar, let title = bar.topItem?.title { return title }
        return view.subviews.lazy.compactMap { self.navigationTitle(in: $0) }.first
    }

    private func containsScrollView(_ view: UIView) -> Bool {
        view is UIScrollView || view.subviews.contains(where: containsScrollView)
    }
}

/// An inbox plugin with one conversation waiting on him.
private struct LaunchInboxPlugin: InboxTransport {
    func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue {
        [
            "conversations": [["id": "w-1", "kind": "mail", "subject": "Ship it", "seat": "Engine", "state": "waiting_on_you"]],
            "seats": [["name": "Engine", "agentId": "engine"]],
        ]
    }
}
