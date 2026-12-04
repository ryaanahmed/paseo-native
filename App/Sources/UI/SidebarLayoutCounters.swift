// Development only: how many sidebar groups and rows SwiftUI built, read by the sidebar performance tests.

#if DEBUG
@MainActor enum SidebarLayoutCounters {
    static var groupCount = 0
    static var rowCount = 0
    /// Body runs of the sidebar's Mac controls and of the menu bar's commands, read by the sidebar controls tests.
    static var projectsMenuCount = 0
    static var gearMenuCount = 0
    static var filterLineCount = 0
    static var commandsCount = 0
}
#endif
