import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// A stand-in for the ZeroSub plugin's sign-in calls: records each call and answers from a table. A method it has no
/// answer for fails, so a test that reaches any other plugin method fails too.
actor FakeZeroSubPlugin: ZeroSubTransport {
    struct Call: Equatable {
        let method: String
        let input: [String: JSONValue]
    }

    private(set) var calls: [Call] = []
    private var outputs: [String: JSONValue]
    private var errors: [String: any Error] = [:]
    private var holdingStarts = false
    private var heldStart: CheckedContinuation<Void, Never>?

    init(_ outputs: [String: JSONValue]) { self.outputs = outputs }

    /// What a method answers from now on, as the plugin's state moves on.
    func set(_ method: String, _ output: JSONValue) { outputs[method] = output }

    func fail(_ method: String, with error: (any Error)?) { errors[method] = error }

    /// Holds each start call until `releaseStart()`, like a daemon still launching the provider's tool.
    func holdStarts() { holdingStarts = true }

    func releaseStart() {
        holdingStarts = false
        heldStart?.resume()
        heldStart = nil
    }

    var methods: [String] { calls.map(\.method) }

    func invoke(_ method: String, _ input: [String: JSONValue], timeout: Duration) async throws -> JSONValue {
        calls.append(Call(method: method, input: input))
        if method == ZeroSubPlugin.Method.loginStart, holdingStarts {
            await withCheckedContinuation { heldStart = $0 }
        }
        if let error = errors[method] { throw error }
        guard let output = outputs[method] else { throw HostStore.ActionError.rejected("no method " + method) }
        return output
    }
}

/// The pages the store opened in the browser.
@MainActor final class OpenedPages {
    var urls: [URL] = []
}

enum ZeroSubFixture {
    static let claudePage = URL(string: "https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A54545%2Fcallback")!
    static let claudeCodePage = URL(string: "https://claude.ai/oauth/authorize?redirect_uri=https%3A%2F%2Fconsole.anthropic.com%2Foauth%2Fcode%2Fcallback")!
    static let codexPage = URL(string: "https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A1455")!
    static let codexDevicePage = URL(string: "https://auth.openai.com/codex/device")!

    static func login(_ id: String, family: String = "claude", method: String = "code", step: String,
                      accountId: String? = "claude-a1", url: URL? = nil, codeUrl: URL? = nil, userCode: String? = nil,
                      message: String? = nil) -> JSONValue {
        .object([
            "id": .string(id),
            "family": .string(family),
            "method": .string(method),
            "accountId": accountId.map(JSONValue.string) ?? .null,
            "step": .string(step),
            "url": url.map { JSONValue.string($0.absoluteString) } ?? .null,
            "codeUrl": codeUrl.map { JSONValue.string($0.absoluteString) } ?? .null,
            "userCode": userCode.map(JSONValue.string) ?? .null,
            "message": message.map(JSONValue.string) ?? .null,
            "startedAt": .string("2026-12-08T18:40:00.000Z"),
        ])
    }

    /// The plugin's full state as `zerosub.state` returns it, with members the client does not read.
    static func state(_ logins: [JSONValue], browserSignIn: Bool = true) -> JSONValue {
        .object([
            "accounts": .array([.object(["id": .string("claude-a1"), "home": .string("/tmp/home"), "status": .string("signed_out")])]),
            "agents": .array([]),
            "logins": .array(logins),
            "providers": .object([:]),
            "canReopen": .bool(true),
            "browserSignIn": .bool(browserSignIn),
            "showComposerPill": .bool(false),
            "warnings": .array([]),
        ])
    }

    /// The methods a sign-in may call. Account removal, default, enable and redeem are never among them.
    static let signInMethods: Set<String> = [
        ZeroSubPlugin.Method.state, ZeroSubPlugin.Method.loginStart,
        ZeroSubPlugin.Method.loginCode, ZeroSubPlugin.Method.loginCancel,
    ]
}

@Suite struct ZeroSubSignInRecordTests {
    @Test func decodesALoginAndIgnoresMembersItDoesNotUse() throws {
        var fields = try #require(ZeroSubFixture.login("l1", step: "waiting", codeUrl: ZeroSubFixture.claudeCodePage,
                                                       message: "  Checking the code…  ").objectValue)
        fields["somethingNew"] = .object(["nested": .bool(true)])
        let login = try #require(ZeroSubLogin(.object(fields)))
        #expect(login == ZeroSubLogin(id: "l1", provider: .claude, method: .code, accountId: "claude-a1", step: .waiting,
                                      codeUrl: ZeroSubFixture.claudeCodePage, message: "Checking the code…"))
    }

    @Test func aLoginWithAnUnknownStepOrProviderIsUnreadable() {
        #expect(ZeroSubLogin(ZeroSubFixture.login("l1", step: "paused")) == nil)
        #expect(ZeroSubLogin(ZeroSubFixture.login("l1", family: "gemini", step: "waiting")) == nil)
    }

    @Test func onlyAWebPageIsKeptAsALink() throws {
        let fields = try #require(ZeroSubFixture.login("l1", step: "waiting").objectValue)
        var changed = fields
        changed["url"] = .string("file:///etc/passwd")
        changed["codeUrl"] = .string("javascript:alert(1)")
        let login = try #require(ZeroSubLogin(.object(changed)))
        #expect(login.url == nil)
        #expect(login.codeUrl == nil)
    }

    @Test func stateKeepsReadableLoginsAndDefaultsTheBrowserFlag() throws {
        let state = try #require(ZeroSubSignInState(ZeroSubFixture.state([
            ZeroSubFixture.login("l1", step: "waiting"),
            ZeroSubFixture.login("l2", step: "paused"),
        ], browserSignIn: false)))
        #expect(state.logins.map(\.id) == ["l1"])
        #expect(state.browserSignIn == false)

        let older = try #require(ZeroSubSignInState(.object(["logins": .array([])])))
        #expect(older.browserSignIn)
        #expect(ZeroSubSignInState(.object(["accounts": .array([])])) == nil)
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct ZeroSubSignInModelTests {
    typealias Phase = ZeroSubSignInModel.SignIn.Phase

    private func makeModel(_ plugin: FakeZeroSubPlugin, onThisMac: Bool = false, opened: OpenedPages = OpenedPages(),
                           sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in await Task.yield() }) -> ZeroSubSignInModel {
        ZeroSubSignInModel(client: { ZeroSubSignInClient(transport: plugin) },
                           daemonIsOnThisMac: { onThisMac },
                           openURL: { opened.urls.append($0) },
                           sleep: sleep)
    }

    private func expectOnlySignInCalls(_ plugin: FakeZeroSubPlugin) async {
        for method in await plugin.methods { #expect(ZeroSubFixture.signInMethods.contains(method)) }
    }

    /// Waits for a call a store makes from a task of its own.
    private func waitFor(_ method: String, in plugin: FakeZeroSubPlugin) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await plugin.methods.contains(method)), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func aRemoteHostSignsTheAccountInWithAPastedCode() async throws {
        let plugin = FakeZeroSubPlugin([ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", step: "starting")])
        let opened = OpenedPages()
        let model = makeModel(plugin, opened: opened)

        // Starting names the account, so the plugin signs that account in instead of adding one.
        await model.start(accountId: "claude-a1", provider: .claude)
        #expect(await plugin.calls == [FakeZeroSubPlugin.Call(method: ZeroSubPlugin.Method.loginStart, input: [
            "family": .string("claude"), "accountId": .string("claude-a1"), "method": .string("code"),
        ])])
        #expect(model.accountSignIn("claude-a1")?.phase == .starting)
        #expect(model.followedLogin(for: "claude-a1") == "l1")
        #expect(model.accountSignIn("claude-other") == nil)

        // Claude names both pages; the code route opens the one that shows a code, once.
        await plugin.set(ZeroSubPlugin.Method.state, ZeroSubFixture.state([
            ZeroSubFixture.login("l1", step: "waiting", url: ZeroSubFixture.claudePage, codeUrl: ZeroSubFixture.claudeCodePage),
        ]))
        await model.poll()
        await model.poll()
        #expect(model.signIn?.phase == .waiting(.pasteCode(ZeroSubFixture.claudeCodePage)))
        #expect(opened.urls == [ZeroSubFixture.claudeCodePage])

        await plugin.set(ZeroSubPlugin.Method.loginCode, ZeroSubFixture.login(
            "l1", step: "waiting", codeUrl: ZeroSubFixture.claudeCodePage, message: "Checking the code…"))
        await model.submitCode("  abc#def \n")
        #expect(await plugin.calls.last == FakeZeroSubPlugin.Call(method: ZeroSubPlugin.Method.loginCode,
                                                 input: ["loginId": .string("l1"), "code": .string("abc#def")]))
        #expect(model.signIn?.message == "Checking the code…")
        #expect(model.signIn?.submittingCode == false)

        await plugin.set(ZeroSubPlugin.Method.state, ZeroSubFixture.state([ZeroSubFixture.login("l1", step: "verifying")]))
        await model.poll()
        #expect(model.signIn?.phase == .verifying)
        #expect(model.finishedCount == 0)

        await plugin.set(ZeroSubPlugin.Method.state, ZeroSubFixture.state([ZeroSubFixture.login("l1", step: "done")]))
        await model.poll()
        #expect(model.signIn?.phase == .done)
        #expect(model.finishedCount == 1)
        #expect(model.followedLogin(for: "claude-a1") == nil)

        // A done sign-in is read again by nothing, and counts once.
        let calls = await plugin.calls.count
        await model.poll()
        await model.follow()
        #expect(await plugin.calls.count == calls)
        #expect(model.finishedCount == 1)

        model.dismiss(accountId: "claude-a1")
        #expect(model.signIn == nil)
        #expect(opened.urls == [ZeroSubFixture.claudeCodePage])
        await expectOnlySignInCalls(plugin)
    }

    @Test func aDaemonOnThisMacFinishesInTheBrowserAndCanSwitchToACode() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.state: ZeroSubFixture.state([], browserSignIn: true),
            ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", method: "browser", step: "starting"),
        ])
        let opened = OpenedPages()
        let model = makeModel(plugin, onThisMac: true, opened: opened)

        await model.start(accountId: "claude-a1", provider: .claude)
        #expect(await plugin.methods == [ZeroSubPlugin.Method.state, ZeroSubPlugin.Method.loginStart])
        #expect(await plugin.calls.last?.input["method"] == .string("browser"))

        // The code page can be named before the browser page; the browser route waits for its own page.
        await plugin.set(ZeroSubPlugin.Method.state, ZeroSubFixture.state([
            ZeroSubFixture.login("l1", method: "browser", step: "waiting", codeUrl: ZeroSubFixture.claudeCodePage),
        ]))
        await model.poll()
        #expect(model.signIn?.phase == .starting)
        #expect(opened.urls.isEmpty)

        await plugin.set(ZeroSubPlugin.Method.state, ZeroSubFixture.state([
            ZeroSubFixture.login("l1", method: "browser", step: "waiting", url: ZeroSubFixture.claudePage,
                                 codeUrl: ZeroSubFixture.claudeCodePage),
        ]))
        await model.poll()
        #expect(model.signIn?.phase == .waiting(.browser(ZeroSubFixture.claudePage)))
        #expect(model.signIn?.canUseCode == true)
        #expect(opened.urls == [ZeroSubFixture.claudePage])

        // Claude's sign-in serves both pages, so switching starts nothing new.
        let calls = await plugin.calls.count
        await model.useCode()
        #expect(await plugin.calls.count == calls)
        #expect(model.signIn?.phase == .waiting(.pasteCode(ZeroSubFixture.claudeCodePage)))
        #expect(model.signIn?.canUseCode == false)
        #expect(opened.urls == [ZeroSubFixture.claudePage, ZeroSubFixture.claudeCodePage])

        model.openPage()
        #expect(opened.urls.last == ZeroSubFixture.claudeCodePage)
        await expectOnlySignInCalls(plugin)
    }

    @Test func aDaemonWhoseBrowserCannotFinishUsesACode() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.state: ZeroSubFixture.state([], browserSignIn: false),
            ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", step: "starting"),
        ])
        let model = makeModel(plugin, onThisMac: true)
        await model.start(accountId: "claude-a1", provider: .claude)
        #expect(await plugin.calls.last?.input["method"] == .string("code"))
        #expect(model.signIn?.method == .code)
    }

    @Test func chatGPTShowsTheDeviceCodeAndRestartsToSwitchFromTheBrowser() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.state: ZeroSubFixture.state([]),
            ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", family: "codex", method: "browser", step: "waiting",
                                                                  accountId: "codex-b2", url: ZeroSubFixture.codexPage),
            ZeroSubPlugin.Method.loginCancel: .null,
        ])
        let opened = OpenedPages()
        let model = makeModel(plugin, onThisMac: true, opened: opened)

        await model.start(accountId: "codex-b2", provider: .codex)
        #expect(model.signIn?.phase == .waiting(.browser(ZeroSubFixture.codexPage)))
        #expect(opened.urls == [ZeroSubFixture.codexPage])

        // ChatGPT's code sign-in is a different flow, so switching starts it and cancels the browser one.
        await plugin.set(ZeroSubPlugin.Method.loginStart, ZeroSubFixture.login(
            "l2", family: "codex", method: "code", step: "waiting", accountId: "codex-b2",
            url: ZeroSubFixture.codexDevicePage, userCode: "ABCD-1234", message: "Turn on device codes if asked."))
        await model.useCode()
        await waitFor(ZeroSubPlugin.Method.loginCancel, in: plugin)
        let calls = await plugin.calls
        #expect(calls.contains(FakeZeroSubPlugin.Call(method: ZeroSubPlugin.Method.loginCancel, input: ["loginId": .string("l1")])))
        #expect(calls.contains(FakeZeroSubPlugin.Call(method: ZeroSubPlugin.Method.loginStart, input: [
            "family": .string("codex"), "accountId": .string("codex-b2"), "method": .string("code"),
        ])))
        #expect(model.signIn?.loginId == "l2")
        #expect(model.signIn?.phase == .waiting(.deviceCode(ZeroSubFixture.codexDevicePage, code: "ABCD-1234")))
        #expect(model.signIn?.message == "Turn on device codes if asked.")
        #expect(opened.urls == [ZeroSubFixture.codexPage, ZeroSubFixture.codexDevicePage])
        await expectOnlySignInCalls(plugin)
    }

    @Test func aStartThePluginRefusesShowsItsReason() async throws {
        let plugin = FakeZeroSubPlugin([:])
        await plugin.fail(ZeroSubPlugin.Method.loginStart, with: DaemonConnectionError.rpc(
            requestType: "plugin.rpc.invoke.request", code: "handler_error", message: "Request failed: That account no longer exists."))
        let model = makeModel(plugin)
        await model.start(accountId: "claude-a1", provider: .claude)
        #expect(model.signIn?.phase == .failed("That account no longer exists."))
        #expect(model.followedLogin(for: "claude-a1") == nil)

        // Trying again starts afresh.
        await plugin.fail(ZeroSubPlugin.Method.loginStart, with: nil)
        await plugin.set(ZeroSubPlugin.Method.loginStart, ZeroSubFixture.login("l2", step: "starting"))
        await model.start(accountId: "claude-a1", provider: .claude)
        #expect(model.signIn?.phase == .starting)
        #expect(model.signIn?.loginId == "l2")
    }

    @Test func aSignInThePluginFailsOrCancelsShowsItsMessage() async throws {
        let plugin = FakeZeroSubPlugin([ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", step: "starting")])
        let model = makeModel(plugin)
        await model.start(accountId: "claude-a1", provider: .claude)

        let mismatch = "You signed in as b@example.com, but this is a@example.com."
        await plugin.set(ZeroSubPlugin.Method.state, ZeroSubFixture.state([ZeroSubFixture.login("l1", step: "failed", message: mismatch)]))
        await model.poll()
        #expect(model.signIn?.phase == .failed(mismatch))
        #expect(model.finishedCount == 0)

        await model.start(accountId: "claude-a1", provider: .claude)
        await plugin.set(ZeroSubPlugin.Method.state, ZeroSubFixture.state([ZeroSubFixture.login("l1", step: "canceled")]))
        await model.poll()
        #expect(model.signIn?.phase == .failed(String(localized: "Sign-in was canceled.", bundle: AppBuild.resources)))
    }

    @Test func aSignInTheDaemonNoLongerHoldsHasEnded() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", step: "starting"),
            ZeroSubPlugin.Method.state: ZeroSubFixture.state([ZeroSubFixture.login("l0", step: "waiting")]),
        ])
        let model = makeModel(plugin)
        await model.start(accountId: "claude-a1", provider: .claude)
        await model.poll()
        #expect(model.signIn?.phase == .failed(String(localized: "This sign-in has ended. Start again.", bundle: AppBuild.resources)))
    }

    @Test func aWrongCodeKeepsTheSignInWaitingWithTheReason() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", step: "waiting", codeUrl: ZeroSubFixture.claudeCodePage),
        ])
        await plugin.fail(ZeroSubPlugin.Method.loginCode, with: DaemonConnectionError.rpc(
            requestType: "plugin.rpc.invoke.request", code: "handler_error", message: "Request failed: This sign-in has ended. Start again."))
        let model = makeModel(plugin)
        await model.start(accountId: "claude-a1", provider: .claude)

        await model.submitCode("   ")
        #expect(!(await plugin.methods.contains(ZeroSubPlugin.Method.loginCode)))

        await model.submitCode("abc")
        #expect(model.signIn?.phase == .waiting(.pasteCode(ZeroSubFixture.claudeCodePage)))
        #expect(model.signIn?.codeError == "This sign-in has ended. Start again.")
        #expect(model.signIn?.submittingCode == false)
    }

    @Test func cancelStopsTheSignInAndItsReads() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", step: "starting"),
            ZeroSubPlugin.Method.loginCancel: ZeroSubFixture.login("l1", step: "canceled"),
        ])
        let model = makeModel(plugin)
        await model.start(accountId: "claude-a1", provider: .claude)
        await model.cancel()
        #expect(await plugin.calls.last == FakeZeroSubPlugin.Call(method: ZeroSubPlugin.Method.loginCancel, input: ["loginId": .string("l1")]))
        #expect(model.signIn == nil)

        let calls = await plugin.calls.count
        await model.follow()
        await model.poll()
        #expect(await plugin.calls.count == calls)
    }

    @Test func cancelWhileTheStartIsPendingCancelsWhatItStarts() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", step: "starting"),
            ZeroSubPlugin.Method.loginCancel: .null,
        ])
        await plugin.holdStarts()
        let model = makeModel(plugin)
        let starting = Task { await model.start(accountId: "claude-a1", provider: .claude) }
        await waitFor(ZeroSubPlugin.Method.loginStart, in: plugin)

        await model.cancel()
        #expect(model.signIn == nil)
        await plugin.releaseStart()
        await starting.value
        await waitFor(ZeroSubPlugin.Method.loginCancel, in: plugin)

        #expect(model.signIn == nil)
        #expect(await plugin.calls.last == FakeZeroSubPlugin.Call(method: ZeroSubPlugin.Method.loginCancel, input: ["loginId": .string("l1")]))
    }

    @Test func leavingThePageCancelsAnOpenSignIn() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", step: "starting"),
            ZeroSubPlugin.Method.loginCancel: .null,
        ])
        let model = makeModel(plugin)
        await model.start(accountId: "claude-a1", provider: .claude)
        model.abandon()
        #expect(model.signIn == nil)
        await waitFor(ZeroSubPlugin.Method.loginCancel, in: plugin)
        #expect(await plugin.calls.last == FakeZeroSubPlugin.Call(method: ZeroSubPlugin.Method.loginCancel, input: ["loginId": .string("l1")]))
    }

    @Test func followReadsAtThePluginPagesPaceUntilTheSignInEnds() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", step: "starting"),
            ZeroSubPlugin.Method.state: ZeroSubFixture.state([ZeroSubFixture.login("l1", step: "verifying")]),
        ])
        #expect(ZeroSubSignInModel.pollInterval == .milliseconds(1500))
        let reads = ReadCounter()
        let model = makeModel(plugin) { interval in
            #expect(interval == ZeroSubSignInModel.pollInterval)
            // The plugin finishes the sign-in after the third read.
            if await reads.next() == 3 {
                await plugin.set(ZeroSubPlugin.Method.state, ZeroSubFixture.state([ZeroSubFixture.login("l1", step: "done")]))
            }
        }

        // No sign-in: nothing is read.
        await model.follow()
        #expect(await plugin.calls.isEmpty)

        await model.start(accountId: "claude-a1", provider: .claude)
        await model.follow()
        #expect(model.signIn?.phase == .done)
        #expect(await plugin.methods == [ZeroSubPlugin.Method.loginStart] + Array(repeating: ZeroSubPlugin.Method.state, count: 3))
    }

    @Test func readsThatKeepFailingEndTheSignIn() async throws {
        let plugin = FakeZeroSubPlugin([ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", step: "starting")])
        await plugin.fail(ZeroSubPlugin.Method.state, with: HostStore.ActionError.rejected("connection lost"))
        let model = makeModel(plugin)
        await model.start(accountId: "claude-a1", provider: .claude)

        for _ in 1..<ZeroSubSignInModel.failedReadLimit { await model.poll() }
        #expect(model.signIn?.phase == .starting)
        await model.poll()
        #expect(model.signIn?.phase == .failed("connection lost"))
        await model.follow()
        #expect(await plugin.calls.count == 1 + ZeroSubSignInModel.failedReadLimit)
    }

    @Test func startingAnotherAccountCancelsTheOpenSignIn() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.loginStart: ZeroSubFixture.login("l1", step: "starting"),
            ZeroSubPlugin.Method.loginCancel: .null,
        ])
        let model = makeModel(plugin)
        await model.start(accountId: "claude-a1", provider: .claude)
        await plugin.set(ZeroSubPlugin.Method.loginStart, ZeroSubFixture.login("l2", family: "codex", step: "starting", accountId: "codex-b2"))
        await model.start(accountId: "codex-b2", provider: .codex)
        await waitFor(ZeroSubPlugin.Method.loginCancel, in: plugin)

        #expect(model.accountSignIn("claude-a1") == nil)
        #expect(model.accountSignIn("codex-b2")?.loginId == "l2")
        #expect(await plugin.calls.contains(FakeZeroSubPlugin.Call(method: ZeroSubPlugin.Method.loginCancel, input: ["loginId": .string("l1")])))
    }
}

/// Counts the follow loop's sleeps from its sleep closure.
actor ReadCounter {
    private var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}
