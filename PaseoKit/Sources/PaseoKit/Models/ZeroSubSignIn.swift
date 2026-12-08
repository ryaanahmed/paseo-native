import Foundation

// ZeroSub's sign-in calls: start a sign-in for a provider, pass it a pasted code, cancel it, and read its progress
// from the plugin's state. Each record decodes only the members the client draws, and ignores any other, so the
// plugin can add one without breaking the usage table.

public enum ZeroSubPlugin {
    public static let pluginId = "zerosub"

    /// The plugin's RPC methods, as the client sends them through `plugin.rpc.invoke.request`.
    enum Method {
        static let state = "zerosub.state"
        static let loginStart = "zerosub.login.start"
        static let loginCode = "zerosub.login.code"
        static let loginCancel = "zerosub.login.cancel"
    }

    /// Starting a sign-in launches the provider's command-line tool on the daemon's machine, which can take a while.
    static let startTimeout: Duration = .seconds(60)
    static let callTimeout: Duration = .seconds(15)
}

/// One sign-in the plugin is running or has just finished.
public struct ZeroSubLogin: Sendable, Equatable {
    public enum Step: String, Sendable {
        case starting
        /// The person finishes on the provider's page, and pastes or types a code when the route needs one.
        case waiting
        case verifying
        case done
        case failed
        case canceled
    }

    public enum Method: String, Sendable {
        /// The page's callback reaches the daemon only from a browser on the daemon's own machine.
        case browser
        /// Works from any device: paste a code back (Claude) or type a code on the page (ChatGPT).
        case code
    }

    public let id: String
    public let provider: ZeroSubUsage.Account.Provider
    public let method: Method
    /// The account being signed in; set from the start when an existing account is signed back in.
    public let accountId: String?
    public let step: Step
    /// The page that finishes by itself (browser callback), or the ChatGPT device-code page.
    public let url: URL?
    /// Claude's page that shows a code to paste back.
    public let codeUrl: URL?
    /// The code the person types on ChatGPT's device-code page.
    public let userCode: String?
    /// The plugin's note on the step: a failure, a wrong code, or a hint.
    public let message: String?

    public init(id: String, provider: ZeroSubUsage.Account.Provider, method: Method, accountId: String?, step: Step,
                url: URL? = nil, codeUrl: URL? = nil, userCode: String? = nil, message: String? = nil) {
        self.id = id
        self.provider = provider
        self.method = method
        self.accountId = accountId
        self.step = step
        self.url = url
        self.codeUrl = codeUrl
        self.userCode = userCode
        self.message = message
    }

    public init?(_ value: JSONValue) {
        guard let fields = value.objectValue,
              let id = fields["id"]?.stringValue,
              let provider = fields["family"]?.stringValue.flatMap(ZeroSubUsage.Account.Provider.init(rawValue:)),
              let method = fields["method"]?.stringValue.flatMap(Method.init(rawValue:)),
              let step = fields["step"]?.stringValue.flatMap(Step.init(rawValue:))
        else { return nil }
        self.init(id: id, provider: provider, method: method, accountId: fields["accountId"]?.stringValue, step: step,
                  url: Self.link(fields["url"]), codeUrl: Self.link(fields["codeUrl"]),
                  userCode: Self.text(fields["userCode"]), message: Self.text(fields["message"]))
    }

    /// Only a web page is opened in the browser.
    private static func link(_ value: JSONValue?) -> URL? {
        guard let text = value?.stringValue, let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return url
    }

    private static func text(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

/// The part of the plugin's state a sign-in reads.
public struct ZeroSubSignInState: Sendable, Equatable {
    /// Sign-ins running or finished in the last few minutes. A record the client cannot read is left out.
    public let logins: [ZeroSubLogin]
    /// A browser on the daemon's machine can finish a sign-in. False on servers, containers and daemons started over
    /// SSH, where only the code sign-in works. An older plugin that does not say means true.
    public let browserSignIn: Bool

    public init(logins: [ZeroSubLogin], browserSignIn: Bool) {
        self.logins = logins
        self.browserSignIn = browserSignIn
    }

    public init?(_ value: JSONValue) {
        guard let fields = value.objectValue, let logins = fields["logins"]?.arrayValue else { return nil }
        self.init(logins: logins.compactMap(ZeroSubLogin.init), browserSignIn: fields["browserSignIn"]?.boolValue ?? true)
    }
}

public enum ZeroSubSignInError: Error, Equatable, CustomStringConvertible {
    case invalidResponse(String)

    public var description: String {
        switch self {
        case .invalidResponse(let method): String(localized: "ZeroSub gave an answer this app cannot read (\(method)).", bundle: .module)
        }
    }
}

/// How the client reaches the plugin. The daemon in the app; a fake plugin in tests.
public protocol ZeroSubTransport: Sendable {
    func invoke(_ method: String, _ input: [String: JSONValue], timeout: Duration) async throws -> JSONValue
}

/// The plugin's sign-in calls, decoded.
public struct ZeroSubSignInClient: Sendable {
    let transport: any ZeroSubTransport

    public init(transport: any ZeroSubTransport) { self.transport = transport }

    /// Reads the plugin's state without asking it to refresh usage.
    public func state() async throws -> ZeroSubSignInState {
        let output = try await transport.invoke(ZeroSubPlugin.Method.state, [:], timeout: ZeroSubPlugin.callTimeout)
        guard let state = ZeroSubSignInState(output) else { throw ZeroSubSignInError.invalidResponse(ZeroSubPlugin.Method.state) }
        return state
    }

    /// Signs an existing account back in. Passing its id makes the plugin reuse the account's own credential home,
    /// so the sign-in never adds an account.
    public func start(provider: ZeroSubUsage.Account.Provider, accountId: String, method: ZeroSubLogin.Method) async throws -> ZeroSubLogin {
        try await login(ZeroSubPlugin.Method.loginStart, [
            "family": .string(provider.rawValue),
            "accountId": .string(accountId),
            "method": .string(method.rawValue),
        ], timeout: ZeroSubPlugin.startTimeout)
    }

    public func submitCode(loginId: String, code: String) async throws -> ZeroSubLogin {
        try await login(ZeroSubPlugin.Method.loginCode, ["loginId": .string(loginId), "code": .string(code)],
                        timeout: ZeroSubPlugin.callTimeout)
    }

    /// The plugin answers null for a sign-in it no longer holds.
    public func cancel(loginId: String) async throws {
        _ = try await transport.invoke(ZeroSubPlugin.Method.loginCancel, ["loginId": .string(loginId)],
                                       timeout: ZeroSubPlugin.callTimeout)
    }

    private func login(_ method: String, _ input: [String: JSONValue], timeout: Duration) async throws -> ZeroSubLogin {
        let output = try await transport.invoke(method, input, timeout: timeout)
        guard let login = ZeroSubLogin(output) else { throw ZeroSubSignInError.invalidResponse(method) }
        return login
    }
}

/// The daemon's plugin call, the same one the usage table uses.
struct DaemonZeroSubTransport: ZeroSubTransport {
    let connection: DaemonConnection

    func invoke(_ method: String, _ input: [String: JSONValue], timeout: Duration) async throws -> JSONValue {
        let response = try await connection.request("plugin.rpc.invoke.request", [
            "pluginId": .string(ZeroSubPlugin.pluginId),
            "method": .string(method),
            "input": .object(input),
        ], timeout: timeout)
        guard let output = response["payload"]?["output"] else { throw ZeroSubSignInError.invalidResponse(method) }
        return output
    }
}

extension HostStore {
    public func zeroSubSignInClient() throws -> ZeroSubSignInClient {
        ZeroSubSignInClient(transport: DaemonZeroSubTransport(connection: try conn()))
    }
}
