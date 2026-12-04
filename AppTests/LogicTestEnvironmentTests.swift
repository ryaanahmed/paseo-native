import AppKit
import Foundation
import Testing
@testable import PaseoUI

@Suite @MainActor struct LogicTestEnvironmentTests {
    @Test func usesFrameworkResourcesWithoutAnAppHost() throws {
        #expect(Bundle.main.executableURL?.lastPathComponent == "xctest")
        #expect(AppBuild.metadata === AppBuild.resources)
        #expect(AppBuild.resources.bundleURL.pathExtension == "framework")
        #expect(AppBuild.version != nil)
        #expect(AppBuild.buildNumber != nil)
        #expect(AppBuild.resources.url(forResource: "PaseoKit_PaseoKit", withExtension: "bundle") != nil)
        #expect(String(localized: "复制代码", bundle: AppBuild.resources) == "复制代码")

        let englishURL = try #require(AppBuild.resources.url(forResource: "en", withExtension: "lproj"))
        let english = try #require(Bundle(url: englishURL))
        #expect(english.localizedString(forKey: "复制代码", value: nil, table: nil) == "Copy code")
    }

    @Test func preferencesAndKeychainUseTestNamespaces() throws {
        try #require(AppDefaults.isTesting)
        let appID = try #require(AppBuild.applicationIdentifier)
        #expect(AppDefaults.testingSuite == appID + ".testing.\(getpid())")

        // Read and write a fresh marker through the test domain only.
        let key = UUID().uuidString
        defer { AppDefaults.store.removeObject(forKey: key) }
        AppDefaults.store.set(true, forKey: key)
        let testDomain = AppDefaults.store.persistentDomain(forName: AppDefaults.testingSuite)
        #expect(testDomain?[key] as? Bool == true)

        let suffix = try #require(ProcessInfo.processInfo.environment["PASEO_HOSTS_KEY"])
        #expect(AppModel.hostsKey == "hosts.v1." + suffix)
        #expect(Keychain.service == nil)
    }

    @Test func appKitWindowStaysOffscreen() {
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        #expect(NSApplication.shared.activationPolicy() == .prohibited)
        #expect(!window.isVisible)
        #expect(!window.isKeyWindow)
    }
}
