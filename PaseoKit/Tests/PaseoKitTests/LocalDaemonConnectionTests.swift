import Foundation
import Testing
@testable import PaseoKit

@Suite(.timeLimit(.minutes(1))) struct LocalDaemonConnectionTests {
    @Test func matchingDaemonUsesLoopbackAndSendsTheOriginalHello() async throws {
        let routes = TestRoutes(localDaemon: "paired")
        let connection = try await routes.connect()
        #expect(connection.isLocal)
        #expect(!connection.binaryCiphertext)
        #expect(await connection.serverInfo?.serverId == "paired")
        #expect(await routes.directURLs == [routes.loopbackURL])
        #expect(await routes.directTimeouts == [.seconds(2)])
        #expect(await routes.relayAttempts == 0)
        let hello = await routes.hello
        #expect(hello?["clientId"] == "test-client")
        #expect(hello?["appVersion"] == "test-version")
        #expect(hello?["capabilities"] == ["hello_rejection": true])
        #expect(hello?["auth"] == ["kind": "password", "password": "test-password"])
        await connection.close()
    }

    @Test func refusedLoopbackFallsBackToRelay() async throws {
        let routes = TestRoutes()
        let connection = try await routes.connect()
        #expect(!connection.isLocal)
        #expect(await routes.directURLs == [routes.loopbackURL])
        #expect(await routes.relayAttempts == 1)
    }

    @Test func rejectedLoopbackFallsBackToRelay() async throws {
        let routes = TestRoutes(localDaemon: "paired", rejectHello: true)
        let connection = try await routes.connect()
        #expect(!connection.isLocal)
        #expect(await routes.directURLs == [routes.loopbackURL])
        #expect(await routes.relayAttempts == 1)
    }

    @Test func mismatchedDaemonUsesRelayAndSkipsTheNextLoopbackAttempt() async throws {
        let routes = TestRoutes(localDaemon: "other")
        let first = try await routes.connect()
        let second = try await routes.connect()
        #expect(!first.isLocal)
        #expect(!second.isLocal)
        #expect(await routes.directURLs == [routes.loopbackURL])
        #expect(await routes.relayAttempts == 2)
    }

    @Test func relayFailureSurfacesItsErrorAndAllowsLoopbackOnTheNextConnect() async throws {
        let routes = TestRoutes(localDaemon: "other")
        let first = try await routes.connect()
        #expect(!first.isLocal)

        await routes.replaceDaemonAndFailRelay()
        await #expect(throws: URLError(.networkConnectionLost)) { try await routes.connect() }
        #expect(await routes.directURLs == [routes.loopbackURL])

        let recovered = try await routes.connect()
        #expect(recovered.isLocal)
        #expect(await routes.directURLs == [routes.loopbackURL, routes.loopbackURL])
        #expect(await routes.relayAttempts == 2)
        await recovered.close()
    }

    @Test func directOfferUsesItsOwnAddressWithoutAttemptingLoopback() async throws {
        let routes = TestRoutes(localDaemon: "paired")
        let offer = PairingOffer.direct(serverId: "paired", endpoint: "direct.example:443", useTls: true, password: nil)
        let directURL = try offer.directWebSocketURL()
        let connection = try await routes.connect(offer: offer)
        #expect(!connection.isLocal)
        #expect(await routes.directURLs == [directURL])
        #expect(await routes.directTimeouts == [.seconds(15)])
        #expect(await routes.relayAttempts == 0)
        await connection.close()
    }

    @Test func customTransportGoesStraightToRelay() async throws {
        let routes = TestRoutes(localDaemon: "paired")
        let transport = HelloTransport(serverId: "paired")
        let connection = try await routes.connect(customTransport: transport)
        #expect(!connection.isLocal)
        #expect(await routes.directURLs.isEmpty)
        #expect(await routes.relayAttempts == 1)
        #expect(await routes.customTransport === transport)
    }
}

private actor TestRoutes {
    private static let offer = PairingOffer(serverId: "paired", daemonPublicKeyB64: "", relayEndpoint: "relay.example:443",
                                            useTls: true, requireProtected: false, password: "test-password")
    nonisolated let loopbackURL = URL(string: "ws://127.0.0.1:1/ws")!
    private lazy var loopback = LoopbackDaemon(url: loopbackURL)
    private var localDaemon: String?
    private let rejectHello: Bool
    private var relayFails = false
    private(set) var directURLs: [URL] = []
    private(set) var directTimeouts: [Duration] = []
    private(set) var relayAttempts = 0
    private(set) var customTransport: HelloTransport?
    private(set) var hello: JSONValue?

    init(localDaemon: String? = nil, rejectHello: Bool = false) {
        self.localDaemon = localDaemon
        self.rejectHello = rejectHello
    }

    func connect(offer: PairingOffer? = nil, customTransport: (any FrameTransport)? = nil) async throws -> DaemonConnection {
        let offer = offer ?? Self.offer
        return try await DaemonConnection.connect(
            offer: offer, hello: HelloOptions(clientId: "test-client", password: offer.password, appVersion: "test-version"),
            transport: customTransport, loopback: loopback, direct: openDirect, relay: openRelay)
    }

    func replaceDaemonAndFailRelay() {
        localDaemon = "paired"
        relayFails = true
    }

    private func openDirect(url: URL, hello: HelloOptions, expectedServerId: String, timeout: Duration, isLocal: Bool) async throws -> DaemonConnection {
        directURLs.append(url)
        directTimeouts.append(timeout)
        let transport = HelloTransport(serverId: localDaemon, rejectHello: rejectHello)
        let connection = try await DaemonConnection.connectDirect(
            transport: transport, hello: hello, expectedServerId: expectedServerId, timeout: timeout, isLocal: isLocal)
        self.hello = await transport.hello
        return connection
    }

    private func openRelay(offer: PairingOffer, hello: HelloOptions, timeout: Duration, transport: (any FrameTransport)?,
                           offerBinaryCiphertext: Bool) throws -> DaemonConnection {
        relayAttempts += 1
        customTransport = transport as? HelloTransport
        if relayFails { throw URLError(.networkConnectionLost) }
        return DaemonConnection(channel: transport ?? HelloTransport(serverId: offer.serverId))
    }
}

private actor HelloTransport: FrameTransport {
    private let serverId: String?
    private let rejectHello: Bool
    private var answered = false
    private(set) var hello: JSONValue?

    init(serverId: String?, rejectHello: Bool = false) {
        self.serverId = serverId
        self.rejectHello = rejectHello
    }

    func send(_ frame: WireFrame) throws {
        guard serverId != nil else { throw POSIXError(.ECONNREFUSED) }
        if case .text(let text) = frame { hello = try JSONValue.parse(text) }
    }

    func receive() throws -> WireFrame {
        guard let serverId, !answered else { throw TransportClosed(code: 1000, reason: "") }
        answered = true
        let response: JSONValue
        if rejectHello {
            response = ["type": "hello.rejected", "reason": "incorrect_password"]
        } else {
            response = ["type": "session", "message": [
                "type": "status", "payload": ["status": "server_info", "serverId": .string(serverId)],
            ]]
        }
        return .text(try response.serialized())
    }

    func close(code: Int, reason: String) {}
}
