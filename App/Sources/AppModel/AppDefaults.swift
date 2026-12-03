import Foundation

/// Pass this store to @AppStorage so XCTest never uses the app's preferences domain.
enum AppDefaults {
    static let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil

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
