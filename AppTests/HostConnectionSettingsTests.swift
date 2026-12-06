import Foundation
import Dispatch
import Testing
@testable import PaseoKit
@testable import PaseoUI

@Suite(.serialized) @MainActor struct HostConnectionSettingsTests {
    private func loadedModel() async -> AppModel {
        let model = AppModel()
        await model.loadSavedHosts()
        return model
    }

    @Test func pauseSurvivesModelReloadAndOnlyAffectsSelectedHost() async throws {
        // Use the test scheme's separate Keychain account and preferences only.
        try #require(AppDefaults.isTesting)
        let suffix = try #require(ProcessInfo.processInfo.environment["PASEO_HOSTS_KEY"])
        try #require(!suffix.isEmpty)
        let account = "hosts.v1." + suffix
        let id = "pause-settings-" + UUID().uuidString
        let key = "hostAutoConnectPaused." + id
        let progressKey = "hostReconnectProgress." + id
        defer {
            AppDefaults.store.removeObject(forKey: key)
            AppDefaults.store.removeObject(forKey: progressKey)
            Keychain.delete(account)
        }
        struct StoredHost: Encodable { let label: String; let offer: PairingOffer }
        let fixtures = [id, id + "-other"].map {
            StoredHost(label: $0, offer: .direct(serverId: $0, endpoint: "localhost:1", useTls: false, password: nil))
        }
        Keychain.save(try JSONEncoder().encode(fixtures), account: account)

        let model = await loadedModel()
        let host = try #require(model.host(id))
        model.setAutomaticConnectionPaused(host: host, true)
        #expect(host.state == .paused)
        #expect(model.host(id + "-other")?.automaticConnectionPaused == false)

        let restored = await loadedModel()
        let restoredHost = try #require(restored.host(id))
        restoredHost.start()
        #expect(restoredHost.state == .paused)
        #expect(restored.host(id + "-other")?.automaticConnectionPaused == false)
        restored.setAutomaticConnectionPaused(host: restoredHost, false)
        restoredHost.stop()
        let unpaused = await loadedModel()
        #expect(unpaused.host(id)?.automaticConnectionPaused == false)

        let old = Date().addingTimeInterval(-(15 * 60 + 24 * 60 * 60 + 10))
        let progress = HostReconnectProgress(startedAt: old, failures: 6, retryAt: old)
        AppDefaults.store.set(try JSONEncoder().encode(progress), forKey: progressKey)
        // 客户端长时间没运行留下的旧进度不能在启动时直接暂停，要先真正试连。
        let staleModel = await loadedModel()
        let stale = try #require(staleModel.host(id))
        stale.start()
        #expect(!stale.automaticConnectionPaused)
        stale.stop()
        AppDefaults.store.set(true, forKey: key)
        AppDefaults.store.set(try JSONEncoder().encode(progress), forKey: progressKey)
        let expiredModel = await loadedModel()
        let expiredAfterReload = try #require(expiredModel.host(id))
        #expect(expiredAfterReload.automaticConnectionExpired)
        #expect(expiredAfterReload.reconnectProgress == progress)
        model.setAutomaticConnectionPaused(host: expiredAfterReload, false)
        expiredAfterReload.stop()
        #expect(AppDefaults.store.object(forKey: progressKey) == nil)

        restored.setAutomaticConnectionPaused(host: restoredHost, true)
        restored.removeHost(id)
        #expect(AppDefaults.store.object(forKey: key) == nil)
        let removed = await loadedModel()
        #expect(removed.host(id) == nil)
    }

    @Test func saveWhileTheReadIsPendingPreservesSavedHosts() async throws {
        try #require(AppDefaults.isTesting)
        let account = AppModel.hostsKey
        defer { Keychain.delete(account) }
        struct StoredHost: Encodable { let label: String; let offer: PairingOffer }
        let fixture = StoredHost(label: "Saved host", offer: .direct(serverId: "saved-host", endpoint: "localhost:1",
                                                                     useTls: false, password: nil))
        let data = try JSONEncoder().encode([fixture])
        Keychain.save(data, account: account)
        let model = AppModel()
        let mayReturn = DispatchSemaphore(value: 0)
        let (pending, signalPending) = AsyncStream<Void>.makeStream()
        let load = Task {
            await model.loadSavedHosts { account, launch in
                let result = Keychain.load(account, launch: launch)
                signalPending.yield(())
                signalPending.finish()
                _ = mayReturn.wait(timeout: .now() + .seconds(5))
                return result
            }
        }

        var started = pending.makeAsyncIterator()
        _ = await started.next()
        #expect(model.hosts.isEmpty)
        // Rename normally saves the whole list. Prove the empty list cannot replace the saved item.
        model.rename(host: fixture.offer.serverId, to: "Early edit")
        #expect(Keychain.load(account) == data)
        mayReturn.signal()
        await load.value
        #expect(model.host(fixture.offer.serverId)?.label == fixture.label)
        #expect(Keychain.load(account) == data)
    }
}
