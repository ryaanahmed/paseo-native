#if os(macOS)
import AppKit
import Foundation
import Observation
import PaseoKit

// Signing a signed-out ZeroSub account back in from its row in the usage table. One store per host holds the one
// sign-in the table shows. The calls go through `ZeroSubSignInClient`, which tests drive with a fake plugin; the
// view only draws `signIn` and sends intents.
//
// The flow: read the plugin's state to learn whether a browser on the daemon's machine can finish a sign-in, start
// the sign-in for the account (its id makes the plugin sign that account in instead of adding one), open the page
// the plugin names once, then read the plugin's state every poll interval until the sign-in is done, fails or is
// canceled. A Claude code sign-in also sends the pasted code.

@MainActor @Observable
final class ZeroSubSignInModel {
    /// The plugin's own page reads its state this often while a sign-in runs. Nothing is read when none runs.
    nonisolated static let pollInterval: Duration = .milliseconds(1500)
    /// Reads that fail in a row before the sign-in is shown as failed rather than polled on.
    nonisolated static let failedReadLimit = 8

    struct SignIn: Equatable {
        /// What the person does to finish, with the page to open.
        enum Route: Equatable {
            /// The daemon runs on this Mac: the page's callback reaches it, so the sign-in finishes by itself.
            case browser(URL)
            /// Claude: sign in on the page, then paste the code it shows.
            case pasteCode(URL)
            /// ChatGPT: type this code on the page.
            case deviceCode(URL, code: String)

            var page: URL {
                switch self {
                case .browser(let url), .pasteCode(let url), .deviceCode(let url, _): url
                }
            }
        }

        enum Phase: Equatable {
            /// The start call has not answered, or the plugin has not named a page yet.
            case starting
            case waiting(Route)
            case verifying
            case done
            case failed(String)
        }

        let accountId: String
        let provider: ZeroSubUsage.Account.Provider
        var method: ZeroSubLogin.Method
        /// Set once the start call answers.
        var loginId: String?
        var phase: Phase = .starting
        /// The plugin's note while the person signs in: a wrong code, the code being checked, a hint.
        var message: String?
        var submittingCode = false
        var codeError: String?

        var isOpen: Bool {
            switch phase {
            case .starting, .waiting, .verifying: true
            case .done, .failed: false
            }
        }

        /// The browser route works only at the daemon's machine; a code works from anywhere.
        var canUseCode: Bool { isOpen && method == .browser }
    }

    private(set) var signIn: SignIn?
    /// Counts finished sign-ins. The usage table reads it and reloads on each change.
    private(set) var finishedCount = 0

    @ObservationIgnored private let makeClient: @MainActor () throws -> ZeroSubSignInClient
    /// The connection reaches a daemon on this Mac, whose browser callback this Mac's browser can reach.
    @ObservationIgnored private let daemonIsOnThisMac: @MainActor () -> Bool
    @ObservationIgnored private let openURL: @MainActor (URL) -> Void
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    /// Each start or cancel gets a number; only the newest one's answers count.
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var lastLogin: ZeroSubLogin?
    @ObservationIgnored private var openedPage: URL?
    @ObservationIgnored private var failedReads = 0

    init(client: @escaping @MainActor () throws -> ZeroSubSignInClient,
         daemonIsOnThisMac: @escaping @MainActor () -> Bool,
         openURL: @escaping @MainActor (URL) -> Void,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        makeClient = client
        self.daemonIsOnThisMac = daemonIsOnThisMac
        self.openURL = openURL
        self.sleep = sleep
    }

    convenience init(host: HostStore) {
        self.init(client: { try host.zeroSubSignInClient() },
                  daemonIsOnThisMac: { host.isLocalConnection },
                  openURL: { _ = NSWorkspace.shared.open($0) })
    }

    /// The sign-in this account's row draws.
    func accountSignIn(_ accountId: String) -> SignIn? {
        signIn?.accountId == accountId ? signIn : nil
    }

    /// The sign-in whose progress this account's row reads, while one runs.
    func followedLogin(for accountId: String) -> String? {
        guard let signIn = accountSignIn(accountId), signIn.isOpen else { return nil }
        return signIn.loginId
    }

    // MARK: Intents

    /// Starts signing the account in, replacing any sign-in this table had open. With no method given, the browser
    /// route is used when the daemon runs on this Mac and the plugin says its browser can finish; otherwise a code.
    func start(accountId: String, provider: ZeroSubUsage.Account.Provider, method requested: ZeroSubLogin.Method? = nil) async {
        if let current = signIn, current.isOpen, let loginId = current.loginId { cancelInPlugin(loginId) }
        attempt += 1
        let mine = attempt
        lastLogin = nil
        openedPage = nil
        failedReads = 0
        signIn = SignIn(accountId: accountId, provider: provider, method: requested ?? .code)

        do {
            let client = try makeClient()
            var method = requested ?? .code
            if requested == nil, daemonIsOnThisMac() {
                let state = try await client.state()
                guard mine == attempt else { return }
                method = state.browserSignIn ? .browser : .code
                signIn?.method = method
            }
            let login = try await client.start(provider: provider, accountId: accountId, method: method)
            // Canceled, or replaced by a newer start, while the plugin was starting this one.
            guard mine == attempt else {
                cancelInPlugin(login.id)
                return
            }
            signIn?.loginId = login.id
            apply(login)
        } catch {
            guard mine == attempt else { return }
            signIn?.phase = .failed(Self.describe(error))
        }
    }

    /// Opens the sign-in page again, for a person who closed the tab.
    func openPage() {
        guard case .waiting(let route) = signIn?.phase else { return }
        openURL(route.page)
    }

    /// Switches a browser sign-in to a code. Claude's sign-in serves both pages at once, so only the page changes;
    /// ChatGPT's needs a new sign-in.
    func useCode() async {
        guard let current = signIn, current.canUseCode else { return }
        switch current.provider {
        case .claude:
            signIn?.method = .code
            if let lastLogin { apply(lastLogin) }
        case .codex:
            await start(accountId: current.accountId, provider: current.provider, method: .code)
        }
    }

    func submitCode(_ text: String) async {
        let code = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, let current = signIn, case .waiting(.pasteCode) = current.phase,
              let loginId = current.loginId, !current.submittingCode else { return }
        let mine = attempt
        signIn?.submittingCode = true
        signIn?.codeError = nil
        do {
            let login = try await makeClient().submitCode(loginId: loginId, code: code)
            guard mine == attempt else { return }
            signIn?.submittingCode = false
            apply(login)
        } catch {
            guard mine == attempt else { return }
            signIn?.submittingCode = false
            signIn?.codeError = Self.describe(error)
        }
    }

    /// Stops the sign-in and puts the row back to its Sign in button.
    func cancel() async {
        guard let current = signIn else { return }
        attempt += 1
        signIn = nil
        lastLogin = nil
        openedPage = nil
        if current.isOpen, let loginId = current.loginId {
            _ = try? await makeClient().cancel(loginId: loginId)
        }
    }

    /// Clears a finished or failed sign-in from the row. An open one stays.
    func dismiss(accountId: String) {
        guard let current = accountSignIn(accountId), !current.isOpen else { return }
        signIn = nil
    }

    /// The table is going away: stop any open sign-in, as the plugin's own page does when its dialog closes.
    func abandon() {
        guard let current = signIn else { return }
        attempt += 1
        signIn = nil
        if current.isOpen, let loginId = current.loginId { cancelInPlugin(loginId) }
    }

    // MARK: Progress

    /// Reads the plugin's state every poll interval while the sign-in is open, and returns when it is not. The row
    /// drawing the sign-in runs this from its task, so leaving the page stops it.
    func follow() async {
        while let current = signIn, current.isOpen, current.loginId != nil, !Task.isCancelled {
            do { try await sleep(Self.pollInterval) } catch { return }
            await poll()
        }
    }

    /// One read of the plugin's state, applied to the open sign-in.
    func poll() async {
        guard let current = signIn, current.isOpen, let loginId = current.loginId else { return }
        let mine = attempt
        do {
            let state = try await makeClient().state()
            guard mine == attempt, signIn?.loginId == loginId else { return }
            failedReads = 0
            if let login = state.logins.first(where: { $0.id == loginId }) {
                apply(login)
            } else {
                // The daemon restarted, or the plugin dropped the sign-in.
                signIn?.phase = .failed(String(localized: "This sign-in has ended. Start again.", bundle: AppBuild.resources))
            }
        } catch {
            guard mine == attempt else { return }
            failedReads += 1
            if failedReads >= Self.failedReadLimit { signIn?.phase = .failed(Self.describe(error)) }
        }
    }

    /// Takes the plugin's record of the sign-in into the row's state, and opens the page the first time the route
    /// names it.
    private func apply(_ login: ZeroSubLogin) {
        guard var next = signIn, next.loginId == login.id else { return }
        lastLogin = login
        let wasDone = next.phase == .done

        switch login.step {
        case .starting:
            next.phase = .starting
        case .waiting:
            next.phase = Self.route(provider: next.provider, method: next.method, login: login).map(SignIn.Phase.waiting) ?? .starting
            next.message = login.message
        case .verifying:
            next.phase = .verifying
            next.message = nil
        case .done:
            next.phase = .done
            next.message = nil
        case .failed:
            next.phase = .failed(login.message ?? String(localized: "Sign-in failed.", bundle: AppBuild.resources))
        case .canceled:
            next.phase = .failed(login.message ?? String(localized: "Sign-in was canceled.", bundle: AppBuild.resources))
        }

        if next != signIn { signIn = next }
        if next.phase == .done, !wasDone { finishedCount += 1 }
        if case .waiting(let route) = next.phase, route.page != openedPage {
            openedPage = route.page
            openURL(route.page)
        }
    }

    /// Which page the person opens and what they do there, once the plugin has named the page. Claude names both
    /// pages; the browser route waits for the one whose callback reaches the daemon.
    static func route(provider: ZeroSubUsage.Account.Provider, method: ZeroSubLogin.Method, login: ZeroSubLogin) -> SignIn.Route? {
        switch provider {
        case .claude:
            if method == .browser { return login.url.map(SignIn.Route.browser) }
            return login.codeUrl.map(SignIn.Route.pasteCode)
        case .codex:
            guard let url = login.url else { return nil }
            if let code = login.userCode { return .deviceCode(url, code: code) }
            return method == .browser ? .browser(url) : nil
        }
    }

    private func cancelInPlugin(_ loginId: String) {
        let client = try? makeClient()
        Task { _ = try? await client?.cancel(loginId: loginId) }
    }

    /// The plugin's own words for a failed call, without the daemon's wrapping.
    static func describe(_ error: any Error) -> String {
        if case DaemonConnectionError.rpc(_, _, let message) = error {
            let prefix = "Request failed: "
            return message.hasPrefix(prefix) ? String(message.dropFirst(prefix.count)) : message
        }
        return String(describing: error)
    }
}
#endif
