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

    static let testingSuite = (AppBuild.applicationIdentifier ?? "paseo") + ".testing"

    // UserDefaults is thread-safe but is not marked Sendable.
    nonisolated(unsafe) static let store: UserDefaults = {
        guard isTesting else { return .standard }
        guard let isolated = UserDefaults(suiteName: testingSuite) else {
            preconditionFailure("Could not open the isolated test preferences suite")
        }
        return isolated
    }()
}
