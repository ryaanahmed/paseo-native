#if DEBUG && os(macOS)
// Sample real view bodies in the daily-use harness without changing their observation dependencies.
@MainActor enum DailyUseBodyCounters {
    struct Counts {
        var root = 0
        var workspace = 0
        var composer = 0
        var composerTasks = 0
    }

    static var counts: Counts?
}
#endif
