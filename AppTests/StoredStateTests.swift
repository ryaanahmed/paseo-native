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
