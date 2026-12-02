// Development only: how many sidebar groups and rows SwiftUI built, read by the sidebar performance tests.

#if DEBUG
@MainActor enum SidebarLayoutCounters {
    static var groupCount = 0
    static var rowCount = 0
}
#endif
