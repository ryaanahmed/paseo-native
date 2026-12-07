import Foundation
import Testing
@testable import PaseoKit

@Suite(.timeLimit(.minutes(1))) @MainActor struct HostReconnectTests {
    @Test func hostShowsLocalTransportWhileConnected() async throws {
        let offer = PairingOffer(serverId: "test", daemonPublicKeyB64: "", relayEndpoint: "relay.example:443",
                                 useTls: true, requireProtected: false, password: nil)
        let host = HostStore(offer: offer, label: "test", clientId: "test-client", appVersion: "test")
        host.openConnection = { _, hello in
            let connection = DaemonConnection(channel: RetryTransport(), isLocal: true)
            try await connection.handshake(hello: hello, expectedServerId: offer.serverId)
            return connection
        }
        defer { host.stop() }
        #expect(!host.isLocalConnection)
        host.start()
        try await eventually { host.state == .connected }
        #expect(host.isLocalConnection)
        host.setAutomaticConnectionPaused(true)
        #expect(!host.isLocalConnection)
    }

    @Test func retriesForFifteenMinutesThenEveryMinuteForOneDayBeforePausing() async throws {
        let driver = RetryDriver()
        let began = driver.clock.now
        let host = makeHost(driver)
        defer { host.stop() }
        var savedPause = false
        host.onReconnectStateChange = { paused, _ in savedPause = paused }
        host.start()
        while driver.clock.now < began.addingTimeInterval(15 * 60) {
            let delay = try #require(await driver.nextDelay())
            #expect(delay > 0 && delay <= 30)
            await driver.releaseWait()
        }
        #expect(await driver.nextDelay() == 60)
        let attemptsAtSlowStart = await driver.attempts
        for interval in 0..<1440 {
            #expect(host.reconnectProgress?.startedAt == began)
            await driver.releaseWait()
            if interval < 1439 { #expect(await driver.nextDelay() == 60) }
        }
        try await eventually { host.state == .paused }
        #expect(driver.clock.now == began.addingTimeInterval(15 * 60 + 24 * 60 * 60))
        // The cutoff itself is a real attempt; only its failure pauses the host.
        #expect(await driver.attempts == attemptsAtSlowStart + 1440)
        #expect(host.automaticConnectionExpired && savedPause)
        host.start()
        host.reconnectNow()
        #expect(host.state == .paused)
        host.setAutomaticConnectionPaused(false)
        #expect(await driver.nextDelay() == 1.5)
        #expect(host.reconnectProgress?.startedAt == driver.clock.now)
        #expect(!host.automaticConnectionExpired && !savedPause)
    }

    @Test func restoringOutageProbesImmediatelyAndPreservesItsDeadline() async throws {
        let driver = RetryDriver()
        let saved = HostReconnectProgress(startedAt: driver.clock.now.addingTimeInterval(-25 * 60), failures: 4,
                                          retryAt: driver.clock.now.addingTimeInterval(15 * 60))
        let restored = makeHost(driver, progress: saved)
        defer { restored.stop() }
        restored.start()
        #expect(await driver.nextDelay() == 60)
        #expect(await driver.attempts == 1)
        #expect(restored.reconnectProgress?.failures == 5)
        #expect(restored.reconnectProgress?.startedAt == saved.startedAt)
    }

    @Test func slowRetryRunningLateKeepsTheOutageBudget() async throws {
        let driver = RetryDriver()
        let began = driver.clock.now.addingTimeInterval(-25 * 60)
        let host = makeHost(driver, progress: .init(startedAt: began, failures: 4, retryAt: driver.clock.now))
        defer { host.stop() }
        host.start()
        #expect(await driver.nextDelay() == 60)
        await driver.releaseWait(advanceBy: 3 * 60)
        #expect(await driver.nextDelay() == 60)
        #expect(host.reconnectProgress?.startedAt == began)
        #expect(host.reconnectProgress?.failures == 6)
    }

    @Test func satisfiedPathWakesAnOfflineHostAndDoesNotRestartItsHandshake() async throws {
        let driver = RetryDriver()
        let began = driver.clock.now.addingTimeInterval(-45 * 60)
        let host = makeHost(driver, progress: .init(startedAt: began, failures: 4, retryAt: driver.clock.now))
        let path = FakePathSource()
        let monitor = path.monitor(host)
        defer { withExtendedLifetime(monitor) { host.stop() } }
        host.start()
        #expect(await driver.nextDelay() == 60)

        // Model a legacy retry date far ahead of the clock without releasing the pending timer.
        driver.clock.advance(-24 * 60)
        let retryAt = try #require(host.reconnectProgress?.retryAt)
        #expect(retryAt.timeIntervalSince(driver.clock.now) == 1_500.0)
        let open = host.openConnection
        let gate = LateHandshake()
        host.openConnection = { _, _ in try await gate.wait() }
        path.send(true)
        path.send(false)
        #expect(await driver.attempts == 1)
        await driver.setAvailable()
        path.send(true)
        path.send(true)
        try await eventually { await gate.isWaiting }
        // A satisfied-to-satisfied update during a slow probe must not cancel it.
        path.send(true)
        let connection = try await open(host.offer, .init(clientId: "test"))
        await gate.accept(connection)
        try await eventually { host.state == .connected }
        #expect(await gate.attempts == 1)
        #expect(await driver.attempts == 2)
        #expect(host.reconnectProgress == nil)
    }

    @Test func usablePathKeepsTheOutageBudgetWhenItsProbeFails() async throws {
        let driver = RetryDriver()
        let began = driver.clock.now.addingTimeInterval(-25 * 60)
        let host = makeHost(driver, progress: .init(startedAt: began, failures: 4, retryAt: driver.clock.now))
        let path = FakePathSource()
        let monitor = path.monitor(host)
        defer { withExtendedLifetime(monitor) { host.stop() } }
        host.start()
        #expect(await driver.nextDelay() == 60)
        driver.clock.advance(45 * 60)
        path.send(true)
        path.send(true)
        #expect(await driver.nextDelay() == 60)
        #expect(await driver.attempts == 2)
        #expect(host.reconnectProgress?.startedAt == began)
    }

    @Test func pathUpdatesDoNotWakePausedOrExpiredHosts() async throws {
        let driver = RetryDriver()
        let began = driver.clock.now.addingTimeInterval(-(15 * 60 + 24 * 60 * 60 - 10))
        let expired = makeHost(driver, progress: .init(startedAt: began, failures: 6, retryAt: driver.clock.now))
        let pausedDriver = RetryDriver()
        let paused = makeHost(pausedDriver, paused: true)
        let path = FakePathSource()
        let monitor = path.monitor(expired, paused)
        defer {
            withExtendedLifetime(monitor) {
                expired.stop()
                paused.stop()
            }
        }
        path.send(false)
        expired.start()
        paused.start()
        #expect(await driver.nextDelay() == 10)
        driver.clock.advance(10)
        path.send(true)
        for _ in 0..<20 { await Task.yield() }
        #expect(await driver.attempts == 1)
        // Only the scheduled cutoff attempt can transition an expired outage to paused.
        await driver.releaseWait(advanceBy: 0)
        try await eventually { expired.automaticConnectionExpired }
        path.send(true)
        #expect(expired.state == .paused)
        #expect(paused.state == .paused)
        #expect(await driver.attempts == 2)
        #expect(await pausedDriver.attempts == 0)
    }

    @Test func wakeAfterLongSleepTriesBeforePausingAndRestartsTheBudget() async throws {
        let driver = RetryDriver()
        let began = driver.clock.now
        driver.clock.advance(15 * 60 + 24 * 60 * 60 - 10)
        let progress = HostReconnectProgress(startedAt: began, failures: 6,
                                            retryAt: driver.clock.now.addingTimeInterval(30 * 60))
        let host = makeHost(driver, progress: progress)
        defer { host.stop() }
        host.start()
        #expect(await driver.nextDelay() == 10)
        // Asleep for two days: the deadline passed without any attempt, so try first.
        await driver.releaseWait(advanceBy: 2 * 24 * 60 * 60)
        #expect(await driver.nextDelay() == 1.5)
        #expect(await driver.attempts == 2)
        #expect(!host.automaticConnectionPaused)
        #expect(host.reconnectProgress?.failures == 1)

        // Relaunching long after the saved outage also attempts, and an online host connects.
        await driver.setAvailable()
        let relaunched = makeHost(driver, progress: progress)
        defer { relaunched.stop() }
        relaunched.start()
        try await eventually { relaunched.state == .connected }
        #expect(!relaunched.automaticConnectionPaused)
        #expect(relaunched.reconnectProgress == nil)
    }

    @Test func foregroundTriesSlowPhaseHostNowWithoutResettingBudget() async throws {
        let driver = RetryDriver()
        let began = driver.clock.now
        let host = makeHost(driver)
        defer { host.stop() }
        host.start()
        _ = await driver.nextDelay()
        await driver.releaseWait(advanceBy: 15 * 60)
        #expect(await driver.nextDelay() == 60)
        let attempts = await driver.attempts
        host.setAppVisible(false)
        host.setAppVisible(true)
        #expect(await driver.nextDelay() == 60)
        #expect(await driver.attempts == attempts + 1)
        #expect(host.reconnectProgress?.startedAt == began)
    }

    @Test func successfulRecoveryResetsTheOutageBudget() async throws {
        let driver = RetryDriver()
        let began = driver.clock.now
        let progress = HostReconnectProgress(startedAt: began, failures: 6, retryAt: began)
        driver.clock.advance(15 * 60 + 23 * 60 * 60)
        await driver.setAvailable()
        let host = makeHost(driver, progress: progress)
        defer { host.stop() }
        host.start()
        try await eventually { host.state == .connected }
        #expect(host.reconnectProgress == nil)
        // An established connection must not expire with its previous outage.
        driver.clock.advance(2 * 60 * 60)
        host.setAppVisible(false)
        host.setAppVisible(true)
        #expect(!host.automaticConnectionPaused)
        let transport = try #require(await driver.transports.last)
        await transport.close(code: 1001, reason: "new outage")
        #expect(await driver.nextDelay() == 1.5)
        #expect(host.reconnectProgress?.startedAt == driver.clock.now)
    }

    @Test func sustainedOutageStaysOfflineAndForegroundPreservesBackoff() async throws {
        let driver = RetryDriver()
        let host = makeHost(driver)
        defer { host.stop() }
        host.start()
        for (index, expected) in [1.5, 3, 6, 12, 24, 30, 30].enumerated() {
            #expect(await driver.nextDelay() == expected)
            if index >= 2 {
                guard case .offline = host.state else { Issue.record("Long outage must stay offline"); return }
                let before = host.state
                host.setAppVisible(false)
                host.setAppVisible(true)
                host.start()
                #expect(host.state == before)
                #expect(await driver.attempts == index + 1)
            }
            if index < 6 { await driver.releaseWait() }
        }
        let observed = await driver.states
        #expect(observed.count == 7)
        #expect(observed.dropFirst(3).allSatisfy { if case .offline = $0 { true } else { false } })
    }

    @Test func backgroundProbeRecoversAndRebuildsSubscriptions() async throws {
        let driver = RetryDriver()
        let host = makeHost(driver)
        defer { host.stop() }
        host.start()
        for _ in 0..<2 { _ = await driver.nextDelay(); await driver.releaseWait() }
        #expect(await driver.nextDelay() == 6)
        await driver.setAvailable()
        await driver.releaseWait()
        try await eventually { host.state == .connected }
        let transport = try #require(await driver.transports.last)
        #expect(await transport.requests.contains("session.events.set_subscription.request"))
        #expect(await transport.requests.contains("fetch_workspaces_request"))
        #expect(await transport.requests.contains("fetch_agents_request"))
        await transport.close(code: 1001, reason: "network lost again")
        #expect(await driver.nextDelay() == 1.5)
    }

    @Test func foregroundDirectoryFollowsBothCursorsAndIgnoresWorkerProjects() async throws {
        let transport = RetryTransport(directoryFixture: true)
        let host = HostStore(offer: .direct(serverId: "test", endpoint: "localhost:6767", useTls: false, password: nil), label: "test", clientId: "test-client", appVersion: "test")
        host.openConnection = { _, hello in
            let connection = DaemonConnection(channel: transport)
            try await connection.handshake(hello: hello, expectedServerId: "test")
            return connection
        }
        defer { host.stop() }
        host.start()
        try await eventually { host.state == .connected }
        #expect(Set(host.agents.keys) == ["foreground-1", "foreground-2"])
        #expect(Set(host.workspaces.keys) == ["workspace-1", "workspace-2"])
        #expect(Set(host.projects.keys) == ["project-1", "project-2", "empty"])

        let requests = await transport.directoryRequests
        try #require(requests.count == 4)
        for (first, last) in [(0, 1), (2, 3)] {
            #expect(requests[first]["subscribe"] != nil)
            #expect(requests[last]["subscribe"] == nil)
            #expect(requests[last]["page"]?["cursor"]?.stringValue == "next")
            #expect(requests[first]["filter"]?["includeBackground"]?.boolValue == false)
            #expect(requests[last]["filter"] == requests[first]["filter"])
        }

        await transport.push("project.update", [
            "kind": "upsert", "project": ["projectId": "worker-project"],
        ])
        await transport.push("workspace_update", [
            "subscriptionId": "workspaces", "kind": "remove", "id": "workspace-1",
            "emptyProject": ["projectId": "project-1", "projectDisplayName": "Empty now"],
        ])
        await transport.push("agent_update", [
            "subscriptionId": "agents", "kind": "upsert",
            "agent": ["id": "worker", "background": true, "workspaceId": "workspace-2"],
        ])
        try await eventually { host.pushCounts["agent_update"] == 1 }
        #expect(host.projects["worker-project"] == nil)
        #expect(host.workspaces["workspace-1"] == nil)
        #expect(host.projects["project-1"]?.displayName == "Empty now")
        #expect(host.agents["worker"] == nil)

        // Children, background workspaces included, arrive on their own read and subscription and stay out of `agents`.
        try await eventually { host.childSummaries["child"] != nil }
        let childRequests = await transport.childSummaryRequests
        #expect(childRequests.count == 1)
        #expect(childRequests.first?["subscribe"] != nil)
        #expect(Set(host.childSummaries.keys) == ["child"])
        await transport.push("agent_update", [
            "subscriptionId": "children", "kind": "upsert",
            "agent": ["id": "child", "status": "error", "labels": ["paseo.parent-agent-id": "foreground-1"]],
        ])
        try await eventually { host.childSummaries["child"]?.status == .error }
        #expect(host.agents["child"] == nil)
    }

    @Test func projectListFillsInAfterTheHostAcceptsWorkspaceActions() async throws {
        let transport = RetryTransport(directoryFixture: true, delayProjects: true, delayPlugins: true)
        let host = makeHost([transport])
        defer { host.stop() }
        host.start()
        try await eventually { await transport.hasPendingProjectList }
        try await eventually { await transport.hasPendingPluginCatalog }
        #expect(host.state == .connected)
        #expect(host.agents["foreground-1"]?.workspaceId == "workspace-1")
        #expect(host.projects["project-1"]?.iconRevision == nil)
        try await host.renameWorkspace("workspace-1", title: "Working before enrichment")
        #expect(await transport.requests.contains("workspace.title.set.request"))
        #expect(await transport.hasPendingProjectList)
        #expect(await transport.hasPendingPluginCatalog)

        await transport.releaseProjects([
            ["projectId": "project-1", "projectDisplayName": "Enriched", "projectRootPath": "/projects/one",
             "projectIconRevision": "revision-1"],
            ["projectId": "worker-project"],
        ])
        try await eventually { host.projects["project-1"]?.iconRevision == "revision-1" }
        #expect(Set(host.projects.keys) == ["project-1", "project-2", "empty"])
        #expect(host.projects["project-1"]?.displayName == "Enriched")
        #expect(host.projects["project-1"]?.rootPath == "/projects/one")
        // The sidebar requests icon bytes when it observes the descriptor's revision.
        await host.loadProjectIcon(projectId: "project-1", revision: host.projects["project-1"]?.iconRevision)
        #expect(host.projectIcons["project-1"]?.data == Data([1, 2, 3]))
        await transport.releasePluginCatalog()
        try await eventually { host.plugins.map(\.id) == ["fixture-plugin"] }
    }

    @Test func aProjectListCannotUndoNewerDirectoryState() async throws {
        let transport = RetryTransport(directoryFixture: true, delayProjects: true)
        let host = makeHost([transport])
        defer { host.stop() }
        host.start()
        try await eventually { await transport.hasPendingProjectList }

        await transport.push("project.update", [
            "kind": "upsert", "project": ["projectId": "project-1", "projectDisplayName": "Renamed"],
        ])
        // Removing and recreating the same descriptor still supersedes the in-flight snapshot.
        await transport.push("workspace_update", [
            "subscriptionId": "workspaces", "kind": "remove", "id": "workspace-2", "removedProjectId": "project-2",
        ])
        await transport.push("workspace_update", [
            "subscriptionId": "workspaces", "kind": "upsert", "workspace": ["id": "workspace-2", "projectId": "project-2"],
        ])
        try await eventually { host.projects["project-1"]?.displayName == "Renamed" && host.pushCounts["workspace_update"] == 2 }
        await transport.releaseProjects([
            ["projectId": "project-1", "projectDisplayName": "Old name"],
            ["projectId": "project-2", "projectDisplayName": "Old incarnation"],
            ["projectId": "empty", "projectIconRevision": "empty-revision"],
        ])
        try await eventually { host.projects["empty"]?.iconRevision == "empty-revision" }
        #expect(host.projects["project-1"]?.displayName == "Renamed")
        #expect(host.projects["project-2"]?.displayName == "project-2")
    }

    @Test func aLateProjectListFromAClosedConnectionCannotChangeTheReplacement() async throws {
        let first = RetryTransport(directoryFixture: true, delayProjects: true)
        let second = RetryTransport(directoryFixture: true, delayProjects: true)
        let host = makeHost([first, second])
        defer { host.stop() }
        host.start()
        try await eventually { await first.hasPendingProjectList }
        await first.close(code: 1001, reason: "test reconnect")
        try await eventually { await second.hasPendingProjectList }
        await second.releaseProjects([["projectId": "project-1", "projectIconRevision": "current"]])
        try await eventually { host.projects["project-1"]?.iconRevision == "current" }

        await first.releaseProjects([["projectId": "project-1", "projectIconRevision": "stale"]])
        try await host.renameWorkspace("workspace-1", title: "On the replacement")
        #expect(host.state == .connected)
        #expect(host.projects["project-1"]?.iconRevision == "current")
    }

    @Test func aFailedProjectListLeavesTheHostOnline() async throws {
        let transport = RetryTransport(directoryFixture: true, delayProjects: true)
        let host = makeHost([transport])
        defer { host.stop() }
        host.start()
        try await eventually { await transport.hasPendingProjectList }
        await transport.releaseProjects(error: true)
        try await host.pinWorkspace("workspace-1", pinned: true)
        #expect(host.state == .connected)
        #expect(Set(host.projects.keys) == ["project-1", "project-2", "empty"])
        #expect(await transport.requests.contains("workspace.pin.set.request"))
    }

    @Test func quickReconnectsShareOneAutomaticProviderRecheck() async throws {
        let first = RetryTransport(unavailableProvider: "first")
        let second = RetryTransport(unavailableProvider: "second")
        let third = RetryTransport(unavailableProvider: "third")
        let host = makeHost([first, second, third])
        let refresh = "refresh_providers_snapshot_request"
        defer { host.stop() }
        host.start()
        try await eventually { await first.requests.contains(refresh) }
        #expect(host.state == .connected)
        let requests = await first.requests
        let bootstrapConfig = try #require(requests.firstIndex(of: "get_daemon_config_request"))
        let automaticRefresh = try #require(requests.firstIndex(of: refresh))
        #expect(bootstrapConfig < automaticRefresh)

        await first.close(code: 1001, reason: "first reconnect")
        try await eventually { host.providers.first?["label"]?.stringValue == "second" }
        await second.close(code: 1001, reason: "second reconnect")
        try await eventually { host.providers.first?["label"]?.stringValue == "third" }
        #expect(host.state == .connected)
        #expect(await first.requests.filter { $0 == refresh }.count == 1)
        #expect(await second.requests.contains(refresh) == false)
        #expect(await third.requests.contains(refresh) == false)

        await host.refreshProviders(cwd: nil)
        #expect(await third.requests.filter { $0 == refresh }.count == 1)
    }

    @Test func manualRetryRestartsImmediatelyButPauseCannotBeBypassed() async throws {
        let driver = RetryDriver()
        let host = makeHost(driver)
        defer { host.stop() }
        host.start()
        for _ in 0..<2 { _ = await driver.nextDelay(); await driver.releaseWait() }
        #expect(await driver.nextDelay() == 6)
        let oldStart = host.reconnectProgress?.startedAt
        host.reconnectNow()
        #expect(await driver.nextDelay() == 1.5)
        #expect(host.reconnectProgress?.startedAt != oldStart)
        host.setAutomaticConnectionPaused(true)
        #expect(host.state == .paused)
        host.start()
        host.reconnectNow()
        host.setAppVisible(false)
        host.setAppVisible(true)
        await #expect(throws: HostStore.ActionError.self) { try await host.prepareForCompanionRequest() }
        #expect(host.state == .paused)
        #expect(await driver.attempts == 4)
        host.setAutomaticConnectionPaused(false)
        #expect(await driver.nextDelay() == 1.5)
        #expect(await driver.attempts == 5)
    }

    @Test func restoredPausePreventsInitialConnection() async throws {
        let driver = RetryDriver()
        let host = makeHost(driver, paused: true)
        defer { host.stop() }
        host.start()
        host.updatePassword("new-test-password")
        #expect(host.state == .paused)
        #expect(await driver.attempts == 0)
        host.setAutomaticConnectionPaused(false)
        #expect(await driver.nextDelay() == 1.5)
        #expect(await driver.attempts == 1)
    }

    @Test func cancelledOldHandshakeCannotOverrideReplacementConnection() async throws {
        let driver = RetryDriver()
        let host = makeHost(driver)
        let gate = LateHandshake()
        host.openConnection = { _, _ in try await gate.wait() }
        defer { host.stop() }
        host.start()
        await gate.started()
        host.setAutomaticConnectionPaused(true)
        host.openConnection = { _, _ in try await driver.open() }
        await driver.setAvailable()
        host.setAutomaticConnectionPaused(false)
        try await eventually { host.state == .connected }
        await gate.reject()
        // Wait for the obsolete run to finish handling its authentication error.
        for _ in 0..<20 { await Task.yield() }
        #expect(host.state == .connected)
        #expect(await host.connection?.isClosed == false)
    }

    @Test func bootstrapFailureClosesEachSocketAndKeepsFailureCount() async throws {
        let driver = RetryDriver()
        await driver.setAvailable(rejectBootstrap: true)
        let host = makeHost(driver)
        defer { host.stop() }
        host.start()
        for delay in [1.5, 3, 6] {
            #expect(await driver.nextDelay() == delay)
            let transport = try #require(await driver.transports.last)
            #expect(await transport.closed)
            #expect(host.connection == nil)
            if delay != 6 { await driver.releaseWait() }
        }
        guard case .offline = host.state else { Issue.record("Bootstrap failures must also back off"); return }
    }

    @Test func authenticationFailureDoesNotRetryOnForegroundOrPathChange() async throws {
        let driver = RetryDriver()
        let host = makeHost(driver)
        let path = FakePathSource()
        let monitor = path.monitor(host)
        host.openConnection = { _, _ in throw DaemonConnectionError.rejected(reason: "incorrect_password") }
        defer { withExtendedLifetime(monitor) { host.stop() } }
        path.send(false)
        host.start()
        try await eventually { if case .failed(_, true) = host.state { true } else { false } }
        let before = host.state
        host.start()
        host.setAppVisible(false)
        host.setAppVisible(true)
        path.send(true)
        #expect(host.state == before)
    }

    @Test func cancellingHandshakeClosesBlockedTransportPromptly() async throws {
        let transport = RetryTransport()
        let task = Task {
            try await withTimeout(.seconds(60), "test handshake") {
                try await transport.receive()
            } onTimeout: {
                await transport.close(code: 1001, reason: "attempt ended")
            }
        }
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { await transport.close(code: 1001, reason: "watchdog") }
        }
        defer { watchdog.cancel() }
        await transport.waitForReceive()
        let start = ContinuousClock.now
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancelled handshake must fail") } catch { }
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(await transport.closed)
    }

    private func makeHost(_ driver: RetryDriver, paused: Bool = false, progress: HostReconnectProgress? = nil) -> HostStore {
        let host = HostStore(offer: .direct(serverId: "test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "Offline test", clientId: "test", appVersion: "test", automaticConnectionPaused: paused, reconnectProgress: progress)
        host.reconnectDate = { driver.clock.now }
        host.openConnection = { [weak host] _, _ in
            if let state = await host?.state { await driver.record(state) }
            return try await driver.open()
        }
        host.waitToReconnect = { try await driver.wait($0) }
        return host
    }

    private func makeHost(_ transports: [RetryTransport]) -> HostStore {
        let driver = TestConnections(transports: transports)
        let host = HostStore(offer: .direct(serverId: "test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "test", clientId: "test", appVersion: "test")
        host.openConnection = { _, hello in try await driver.open(hello) }
        host.waitToReconnect = { _ in }
        return host
    }

    private func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await condition()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(await condition())
    }
}

@MainActor private final class FakePathSource {
    private var receive: (@MainActor @Sendable (Bool) -> Void)?

    func monitor(_ hosts: HostStore...) -> NetworkPathRecovery {
        NetworkPathRecovery(startUpdates: { receive in
            self.receive = receive
            return {}
        }, onRecovery: {
            hosts.forEach { $0.networkPathBecameUsable() }
        })
    }

    func send(_ isSatisfied: Bool) {
        receive?(isSatisfied)
    }
}

private actor TestConnections {
    var transports: [RetryTransport]

    init(transports: [RetryTransport]) { self.transports = transports }

    func open(_ hello: HelloOptions) async throws -> DaemonConnection {
        let transport = try #require(transports.first)
        transports.removeFirst()
        let connection = DaemonConnection(channel: transport)
        try await connection.handshake(hello: hello, expectedServerId: "test")
        return connection
    }
}

private final class RetryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ seconds: TimeInterval) { lock.lock(); defer { lock.unlock() }; date.addTimeInterval(seconds) }
}

private actor RetryDriver {
    nonisolated let clock: RetryClock

    private(set) var attempts = 0
    private(set) var states: [ConnectionState] = []
    private(set) var transports: [RetryTransport] = []
    private var available = false
    private var rejectBootstrap = false
    private var waiters: [UUID: (TimeInterval, CheckedContinuation<Void, Error>)] = [:]
    private let delays: AsyncStream<TimeInterval>
    private let sink: AsyncStream<TimeInterval>.Continuation

    init(clock: RetryClock = RetryClock()) {
        self.clock = clock
        (delays, sink) = AsyncStream.makeStream(of: TimeInterval.self)
    }
    func record(_ state: ConnectionState) { states.append(state) }
    func setAvailable(rejectBootstrap: Bool = false) { available = true; self.rejectBootstrap = rejectBootstrap }
    func open() async throws -> DaemonConnection {
        attempts += 1
        guard available else { throw URLError(.cannotConnectToHost) }
        let transport = RetryTransport(rejectBootstrap: rejectBootstrap)
        transports.append(transport)
        let connection = DaemonConnection(channel: transport)
        try await connection.handshake(hello: .init(clientId: "test"), expectedServerId: "test")
        return connection
    }
    func wait(_ seconds: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiters[id] = (seconds, continuation); sink.yield(seconds) }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) { waiters.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) }
    func releaseWait(advanceBy seconds: TimeInterval? = nil) {
        let pending = waiters; waiters.removeAll()
        clock.advance(seconds ?? pending.values.map { $0.0 }.max() ?? 0)
        for (_, waiter) in pending.values { waiter.resume() }
    }
    func nextDelay() async -> TimeInterval? {
        var iterator = delays.makeAsyncIterator()
        return await iterator.next()
    }
}

private actor LateHandshake {
    private(set) var attempts = 0
    private var continuation: CheckedContinuation<DaemonConnection, Error>?
    var isWaiting: Bool { continuation != nil }
    private let events: AsyncStream<Void>
    private let sink: AsyncStream<Void>.Continuation
    init() { (events, sink) = AsyncStream.makeStream(of: Void.self) }
    func wait() async throws -> DaemonConnection {
        attempts += 1
        try #require(continuation == nil)
        return try await withCheckedThrowingContinuation { continuation = $0; sink.yield(()) }
    }
    func started() async { var iterator = events.makeAsyncIterator(); _ = await iterator.next() }
    func reject() { continuation?.resume(throwing: DaemonConnectionError.rejected(reason: "incorrect_password")); continuation = nil }
    func accept(_ connection: DaemonConnection) {
        continuation?.resume(returning: connection)
        continuation = nil
    }
}

private actor RetryTransport: FrameTransport {
    private var incoming: [WireFrame] = []
    private var receiver: CheckedContinuation<WireFrame, Error>?
    private(set) var closed = false
    private(set) var requests: [String] = []
    private(set) var directoryRequests: [JSONValue] = []
    /// The host-wide child-summary read, which includes background workspaces.
    private(set) var childSummaryRequests: [JSONValue] = []
    private let rejectBootstrap: Bool
    private let directoryFixture: Bool
    private let delayProjects: Bool
    private let delayPlugins: Bool
    private let unavailableProvider: String?
    private var pendingProjectList: JSONValue?
    var hasPendingProjectList: Bool { pendingProjectList != nil }
    private var pendingPluginCatalog: JSONValue?
    var hasPendingPluginCatalog: Bool { pendingPluginCatalog != nil }
    private let receives: AsyncStream<Void>
    private let received: AsyncStream<Void>.Continuation
    init(rejectBootstrap: Bool = false, directoryFixture: Bool = false, delayProjects: Bool = false, delayPlugins: Bool = false,
         unavailableProvider: String? = nil) {
        self.rejectBootstrap = rejectBootstrap
        self.directoryFixture = directoryFixture
        self.delayProjects = delayProjects
        self.delayPlugins = delayPlugins
        self.unavailableProvider = unavailableProvider
        (receives, received) = AsyncStream.makeStream(of: Void.self)
    }
    func send(_ frame: WireFrame) async throws {
        guard !closed else { throw TransportClosed(code: 1001, reason: "test closed") }
        guard case .text(let text) = frame else { return }
        let value = try JSONValue.parse(text)
        if value["type"]?.stringValue == "hello" {
            push("status", ["status": "server_info", "serverId": "test", "features": ["projectCustomIcon": true]])
        } else if let request = value["message"], let type = request["type"]?.stringValue, let id = request["requestId"] {
            requests.append(type)
            if type == "project.list.request", delayProjects {
                pendingProjectList = id
                return
            }
            if type == "plugin.list.request", delayPlugins {
                pendingPluginCatalog = id
                return
            }
            if type == "project.icon.get.request" {
                push("project.icon.get.response", ["requestId": id, "icon": ["data": "AQID"]])
                return
            }
            if type == "get_providers_snapshot_request", let unavailableProvider {
                push("get_providers_snapshot_response", [
                    "requestId": id, "entries": [["provider": "codex", "label": .string(unavailableProvider), "status": "unavailable"]],
                ])
                return
            }
            if directoryFixture, let payload = directoryPayload(type, request: request) {
                var reply = payload
                reply["requestId"] = id
                push(type.replacingOccurrences(of: "_request", with: "_response")
                    .replacingOccurrences(of: ".request", with: ".response"), .object(reply))
                return
            }
            let reject = rejectBootstrap && type == "session.events.set_subscription.request"
            deliver(["type": "session", "message": ["type": .string(reject ? "rpc_error" : type + ".response"),
                "payload": ["requestId": id, "entries": [], "projects": [], "error": reject ? "test bootstrap failure" : .null]]])
        }
    }

    func releaseProjects(_ projects: [JSONValue] = [], error: Bool = false) {
        guard let requestId = pendingProjectList else { return }
        pendingProjectList = nil
        if error {
            push("rpc_error", ["requestId": requestId, "error": "test project list failure"])
        } else {
            push("project.list.response", ["requestId": requestId, "projects": .array(projects)])
        }
    }

    func releasePluginCatalog() {
        guard let requestId = pendingPluginCatalog else { return }
        pendingPluginCatalog = nil
        push("plugin.list.response", ["requestId": requestId, "plugins": [["id": "fixture-plugin", "status": "running"]]])
    }
    private func directoryPayload(_ type: String, request: JSONValue) -> [String: JSONValue]? {
        let first = request["page"]?["cursor"] == nil
        let pageInfo: JSONValue = ["hasMore": .bool(first), "nextCursor": first ? "next" : .null]
        switch type {
        case "fetch_workspaces_request":
            if request["filter"]?["projectId"] != nil { return ["entries": [], "emptyProjects": []] }
            directoryRequests.append(request)
            return first ? [
                "entries": [["id": "workspace-1", "projectId": "project-1"]],
                "emptyProjects": [["projectId": "empty"]],
                "pageInfo": pageInfo, "subscriptionId": "workspaces",
            ] : [
                "entries": [["id": "workspace-2", "projectId": "project-2"]],
                "pageInfo": pageInfo,
            ]
        case "fetch_agents_request" where request["filter"]?["includeBackground"]?.boolValue == true:
            childSummaryRequests.append(request)
            return [
                "entries": [
                    ["agent": ["id": "foreground-1", "workspaceId": "workspace-1"]],
                    ["agent": ["id": "child", "status": "running", "workspaceId": "worker-workspace",
                               "labels": ["paseo.parent-agent-id": "foreground-1"]]],
                ],
                "pageInfo": ["hasMore": false], "subscriptionId": "children",
            ]
        case "fetch_agents_request":
            directoryRequests.append(request)
            return first ? [
                "entries": [
                    ["agent": ["id": "foreground-1", "workspaceId": "workspace-1"]],
                    ["agent": ["id": "worker", "background": true, "workspaceId": "workspace-2"]],
                    ["agent": ["id": "archived", "archivedAt": "2026-12-01T10:00:00Z"]],
                ],
                "pageInfo": pageInfo, "subscriptionId": "agents",
            ] : [
                "entries": [["agent": ["id": "foreground-2", "workspaceId": "workspace-2"]]],
                "pageInfo": pageInfo,
            ]
        case "project.list.request":
            return ["projects": [["projectId": "project-1"], ["projectId": "worker-project"]]]
        default:
            return nil
        }
    }

    func push(_ type: String, _ payload: JSONValue) {
        deliver(["type": "session", "message": ["type": .string(type), "payload": payload]])
    }

    func receive() async throws -> WireFrame {
        if !incoming.isEmpty { return incoming.removeFirst() }
        if closed { throw TransportClosed(code: 1001, reason: "test closed") }
        return try await withCheckedThrowingContinuation { receiver = $0; received.yield(()) }
    }
    func waitForReceive() async { var iterator = receives.makeAsyncIterator(); _ = await iterator.next() }
    func close(code: Int, reason: String) async {
        closed = true
        receiver?.resume(throwing: TransportClosed(code: code, reason: reason)); receiver = nil
    }
    private func deliver(_ value: JSONValue) {
        let frame = WireFrame.text(try! value.serialized())
        if let receiver { self.receiver = nil; receiver.resume(returning: frame) }
        else { incoming.append(frame) }
    }
}
