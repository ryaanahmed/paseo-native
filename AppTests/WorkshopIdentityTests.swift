import Testing
@testable import PaseoKit

@Suite struct WorkshopIdentityTests {
    @Test func stableProjectAndLegacyName() throws {
        let state = try #require(SeatState(try JSONValue.parse("""
        {"schema":"seat.state.v1","seats":[
          {"seat":"Migration","assignmentId":"move","assignmentState":"paused","generation":2,
           "agentId":"second","provider":"codex","model":"selected","thinking":"high",
           "openRuns":[{"agentId":"worker","attemptId":"original"}]},
          {"seat":"Operations"}]}
        """)))
        let project = try #require(state.seats.first)
        #expect(project.id == "move")
        #expect(project.assignmentState == "paused")
        #expect(project.generation == 2)
        #expect(project.provider == "codex")
        #expect(project.model == "selected")
        #expect(project.thinking == "high")
        #expect(project.openRuns.first?.attemptId == "original")
        #expect(state.seats.last?.id == "Operations")
        #expect(state.seats.last?.generation == nil)
    }
}
