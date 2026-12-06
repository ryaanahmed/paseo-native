import Foundation
import Security
import Synchronization

/// Pairing links are keys to a machine and passwords are secrets: both live only in the Keychain.
enum Keychain {
    private static let productionService = "com.gavin.paseo.hosts"
    // XCTest uses process-local items. SSH runs can have a locked login keychain.
    private static let testItems = Mutex<[String: Data]>([:])

    static var service: String? {
        guard !AppDefaults.isTesting else { return nil }
        return AppBuild.isDevelopment ? productionService + ".dev" : productionService
    }

    static func load(_ account: String, launch: StallRecorder? = nil) -> Data? {
        guard let service else { return testItems.withLock { $0[account] } }
        return read(account, service: service, launch: launch)
    }

    private static let developmentSeedMarker = "dev.hostsSeeded"

    // A development build can read the regular host list once to seed its own item.
    static func readDevelopmentSeed(_ account: String, launch: StallRecorder) -> Data? {
        guard !AppDefaults.isTesting, AppBuild.isDevelopment, account == "hosts.v1",
              !AppDefaults.store.bool(forKey: developmentSeedMarker) else { return nil }
        return read(account, service: productionService, launch: launch)
    }

    static func seedDevelopmentHosts(_ data: Data, account: String) {
        save(data, account: account)
        AppDefaults.store.set(true, forKey: developmentSeedMarker)
    }

    static func read(_ account: String, service: String, launch: StallRecorder?,
                     copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching) -> Data? {
        var query = baseQuery(account, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        launch?.launch(.keychainRead)
        let status = copyMatching(query as CFDictionary, &out)
        launch?.launch(.keychainReadDone)
        guard status == errSecSuccess else { return nil }
        return out as? Data
    }

    static func save(_ data: Data, account: String) {
        guard let service else {
            testItems.withLock { $0[account] = data }
            return
        }
        let query = baseQuery(account, service: service)
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if SecItemUpdate(query as CFDictionary, attrs as CFDictionary) == errSecItemNotFound {
            SecItemAdd(query.merging(attrs) { $1 } as CFDictionary, nil)
        }
    }

    static func delete(_ account: String) {
        guard let service else {
            testItems.withLock { _ = $0.removeValue(forKey: account) }
            return
        }
        SecItemDelete(baseQuery(account, service: service) as CFDictionary)
    }

    private static func baseQuery(_ account: String, service: String) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        #if os(iOS)
        q[kSecUseDataProtectionKeychain as String] = true
        #endif
        return q
    }
}
