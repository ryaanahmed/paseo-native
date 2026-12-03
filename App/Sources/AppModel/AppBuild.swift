import Foundation

enum AppBuild {
    static let resources = #bundle

    // A logic test is loaded by xctest. Use the framework's build metadata there.
    static let metadata = Bundle.main.bundleURL.pathExtension == "app"
        && Bundle.main.object(forInfoDictionaryKey: "CFBundleExecutable") as? String == "Paseo"
        ? Bundle.main : resources
    static var applicationIdentifier: String? {
        if metadata === resources {
            return resources.object(forInfoDictionaryKey: "PaseoApplicationBundleIdentifier") as? String
        }
        return metadata.bundleIdentifier
    }
    static var version: String? { metadata.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
    static var buildNumber: String? { metadata.object(forInfoDictionaryKey: "CFBundleVersion") as? String }

    static var isDevelopment: Bool { metadata.object(forInfoDictionaryKey: "PaseoDevBuild") as? Bool == true }

    /// DEV starts with a copy, then keeps its preferences and logical client identity independent.
    static func prepareDevelopmentPreferences() {
        guard !AppDefaults.isTesting, isDevelopment, !AppDefaults.store.bool(forKey: "dev.preferencesSeeded"),
              let source = metadata.object(forInfoDictionaryKey: "PaseoDevSeedBundleID") as? String else { return }
        let defaults = AppDefaults.store
        let values = defaults.persistentDomain(forName: source) ?? [:]
        for (key, value) in values where key != "clientId" {
            defaults.set(value, forKey: key)
        }
        defaults.set(false, forKey: "menuBarExtra")
        defaults.set(true, forKey: "dev.preferencesSeeded")
    }
}
