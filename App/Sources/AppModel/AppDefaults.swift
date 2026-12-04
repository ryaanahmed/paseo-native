import Foundation

/// Pass this store to @AppStorage so XCTest never uses the app's preferences domain.
enum AppDefaults {
    static let isTesting: Bool = {
        let environment = ProcessInfo.processInfo.environment
        #if DEBUG
        // The test scheme can identify the host before XCTest loads its classes.
        if environment["PASEO_HOSTS_KEY"] == "performance-tests" { return true }
        #endif
        return environment["XCTestConfigurationFilePath"] != nil || NSClassFromString("XCTestCase") != nil
    }()

    /// One suite per test process: test processes from other checkouts run on the same Mac, and a
    /// shared suite let one process's settings change under another's running test.
    static let testingSuite = (AppBuild.applicationIdentifier ?? "paseo") + ".testing.\(getpid())"

    // UserDefaults is thread-safe but is not marked Sendable.
    nonisolated(unsafe) static let store: UserDefaults = {
        guard isTesting else { return .standard }
        guard let isolated = UserDefaults(suiteName: testingSuite) else {
            preconditionFailure("Could not open the isolated test preferences suite")
        }
        // The suite belongs to this process alone, so its stored domain goes when the process exits.
        atexit { UserDefaults.standard.removePersistentDomain(forName: AppDefaults.testingSuite) }
        return isolated
    }()
}
