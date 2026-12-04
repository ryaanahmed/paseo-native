#if DEBUG && os(macOS)
// Sample real view bodies in the daily-use harness without changing their observation dependencies.
@MainActor enum DailyUseBodyCounters {
    struct Counts {
        var root = 0
        var workspace = 0
        var composer = 0
        var composerTasks = 0
        var seatCards = 0
        var seatCard = 0
        var seatPlanProgress = 0
        /// Files and parents drawn under an open progress disclosure.
        var seatProgressRows = 0
    }

    static var counts: Counts?
}
#endif
