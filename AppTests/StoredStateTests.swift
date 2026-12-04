import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

@MainActor @Suite struct SessionDisplayCachesTests {
    private func ref(_ index: Int) -> AgentRef { AgentRef(serverId: "host", agentId: "agent-\(index)") }

    /// Opening a ninth session drops the least recent one's reading position and display cache together; the
    /// eight most recent keep theirs.
    @Test func theNinthSessionEvictsTheLeastRecentReadingPosition() {
        let caches = SessionDisplayCaches()
        var reading: [TimelineReadingState] = []
        var display: [DisplayItemCache] = []
        for i in 0..<8 {
            reading.append(caches.readingState(for: ref(i)))
            display.append(caches.cache(for: ref(i)))
        }
        // Revisiting the oldest makes the second the least recent.
        #expect(caches.readingState(for: ref(0)) === reading[0])

        _ = caches.readingState(for: ref(8))
        #expect(caches.readingState(for: ref(0)) === reading[0])
        for i in 2..<8 {
            #expect(caches.readingState(for: ref(i)) === reading[i])
            #expect(caches.cache(for: ref(i)) === display[i])
        }
        #expect(caches.readingState(for: ref(1)) !== reading[1])
        #expect(caches.cache(for: ref(1)) !== display[1])
    }

    @Test func theModelsReadingPositionIsTheCachedOne() {
        let model = AppModel(testHosts: [])
        let first = model.readingState(for: ref(0))
        #expect(model.readingState(for: ref(0)) === first)
        #expect(model.sessionDisplayCaches.readingState(for: ref(0)) === first)
    }
}

@MainActor @Suite struct NavigationDefaultsTests {
    private func storedDestination() -> Destination? {
        AppDefaults.store.data(forKey: "destination").flatMap { try? JSONDecoder().decode(Destination.self, from: $0) }
    }

    /// Several page and tab changes in a row encode and write once, after they stop; quitting or going to the
    /// background writes what is still waiting at once, and the cancelled debounce writes nothing more.
    @Test func navigationIsWrittenOnceAfterChangesStopAndAtOnceOnQuit() async throws {
        let model = AppModel(testHosts: [])
        try await Task.sleep(for: .milliseconds(500))
        let before = model.navigationWrites

        model.destination = .newChat
        model.destination = .projects
        model.tabState["host:workspace"] = WorkspaceTabState()
        #expect(model.navigationWrites == before)
        try await Task.sleep(for: .milliseconds(600))
        #expect(model.navigationWrites == before + 1)
        #expect(storedDestination() == .projects)

        // The app delegate's quit and the scene leaving the screen flush through the same call.
        model.destination = .history
        model.flushPendingWrites()
        #expect(model.navigationWrites == before + 2)
        #expect(storedDestination() == .history)
        try await Task.sleep(for: .milliseconds(600))
        #expect(model.navigationWrites == before + 2)

        model.destination = .projects
        model.setAppVisible(false)
        #expect(model.navigationWrites == before + 3)
        #expect(storedDestination() == .projects)
        model.setAppVisible(true)
    }
}
