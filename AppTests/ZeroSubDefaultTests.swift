import AppKit
import Foundation
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

enum ZeroSubDefaultFixture {
    /// The plugin's full state as `zerosub.state` returns it, with the given accounts as the default and members the
    /// client does not read.
    static func state(defaults: Set<String>) -> JSONValue {
        let accounts: [(String, String)] = [("claude-a1", "claude"), ("claude-a2", "claude"), ("codex-a1", "codex"), ("codex-a2", "codex")]
        return .object([
            "accounts": .array(accounts.map { id, family -> JSONValue in
                .object([
                    "id": .string(id), "family": .string(family), "label": .string(id), "kind": "managed",
                    "status": "ready", "isDefault": .bool(defaults.contains(id)), "home": "/tmp/home",
                    "usage": .null, "agentCount": 2, "somethingNew": .object(["nested": true]),
                ])
            }),
            "agents": .array([]),
            "logins": .array([]),
            "providers": .object([:]),
            "canReopen": true,
            "browserSignIn": true,
            "showComposerPill": false,
            "warnings": .array([]),
        ])
    }

    /// The reopen summary `zerosub.accounts.default` answers with.
    static func summary(reopened: Int = 0, deferred: Int = 0, pending: Int = 0, failed: Int = 0) -> JSONValue {
        .object([
            "reopened": .array((0..<reopened).map { JSONValue.string("r\($0)") }),
            "deferred": .array((0..<deferred).map { JSONValue.string("d\($0)") }),
            "failed": .array((0..<failed).map { JSONValue.object(["agentId": .string("f\($0)"), "error": "Reload failed"]) }),
            "pending": .array((0..<pending).map { JSONValue.string("p\($0)") }),
            "continuedIn": .null,
        ])
    }

    /// The only methods the default control may call. Account removal, enable and redeem are never among them.
    static let methods: Set<String> = [ZeroSubPlugin.Method.state, ZeroSubPlugin.Method.accountsDefault]
}

@Suite struct ZeroSubDefaultRecordTests {
    @Test func defaultsComeFromTheStateAccountsAndNothingElse() throws {
        let defaults = try #require(ZeroSubDefaults(ZeroSubDefaultFixture.state(defaults: ["claude-a2", "codex-a1"])))
        #expect(defaults.accountIds == ["claude-a2", "codex-a1"])

        // A row without a boolean isDefault, or without an id, is not a default.
        let rows: JSONValue = .object(["accounts": .array([
            .object(["id": "one"]),
            .object(["id": "two", "isDefault": "true"]),
            .object(["isDefault": true]),
            .object(["id": "three", "isDefault": true]),
        ])])
        #expect(ZeroSubDefaults(rows)?.accountIds == ["three"])

        #expect(ZeroSubDefaults(.object(["logins": .array([])])) == nil)
        #expect(ZeroSubDefaults(.array([])) == nil)
    }

    @Test func aSummaryCountsEachListAndIgnoresMembersItDoesNotUse() throws {
        var fields = try #require(ZeroSubDefaultFixture.summary(reopened: 2, deferred: 1, pending: 3, failed: 1).objectValue)
        fields["somethingNew"] = .object(["nested": true])
        let summary = try #require(ZeroSubReopenSummary(.object(fields)))
        #expect(summary == ZeroSubReopenSummary(reopened: 2, deferred: 1, pending: 3, failed: 1))
        #expect(!summary.isEmpty)

        // An older plugin leaves `pending` out.
        let older = try #require(ZeroSubReopenSummary(.object(["reopened": .array([]), "deferred": .array([]), "failed": .array([])])))
        #expect(older.isEmpty)
        #expect(ZeroSubReopenSummary(.null) == nil)
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct ZeroSubDefaultModelTests {
    private func makeModel(_ plugin: FakeZeroSubPlugin,
                           sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in await Task.yield() }) -> ZeroSubDefaultModel {
        ZeroSubDefaultModel(client: { ZeroSubDefaultClient(transport: plugin) }, sleep: sleep)
    }

    private func expectOnlyDefaultCalls(_ plugin: FakeZeroSubPlugin) async {
        for method in await plugin.methods { #expect(ZeroSubDefaultFixture.methods.contains(method)) }
    }

    /// Waits for a call a store makes from a task of its own.
    private func waitFor(_ method: String, in plugin: FakeZeroSubPlugin) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await plugin.methods.contains(method)), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func readingTheDefaultsMarksOneAccountPerProvider() async {
        let plugin = FakeZeroSubPlugin([ZeroSubPlugin.Method.state: ZeroSubDefaultFixture.state(defaults: ["claude-a1", "codex-a2"])])
        let model = makeModel(plugin)

        // Until the state is read no row is the default, and no row offers to become it.
        #expect(model.defaultAccountIds == nil)
        #expect(!model.canMakeDefault("claude-a2", status: .ready))

        await model.readDefaults()
        #expect(await plugin.calls == [FakeZeroSubPlugin.Call(method: ZeroSubPlugin.Method.state, input: [:])])
        #expect(model.isDefault("claude-a1"))
        #expect(model.isDefault("codex-a2"))
        #expect(!model.isDefault("claude-a2"))

        // A failed read keeps what was known.
        await plugin.fail(ZeroSubPlugin.Method.state, with: HostStore.ActionError.rejected("offline"))
        await model.readDefaults()
        #expect(model.defaultAccountIds == ["claude-a1", "codex-a2"])
        await expectOnlyDefaultCalls(plugin)
    }

    @Test func onlyASignedInEnabledAccountThatIsNotTheDefaultCanBecomeIt() async {
        let plugin = FakeZeroSubPlugin([ZeroSubPlugin.Method.state: ZeroSubDefaultFixture.state(defaults: ["claude-a1"])])
        let model = makeModel(plugin)
        await model.readDefaults()

        #expect(model.canMakeDefault("claude-a2", status: .ready))
        #expect(model.canMakeDefault("claude-a2", status: .limited))
        #expect(model.canMakeDefault("claude-a2", status: .checking))
        #expect(!model.canMakeDefault("claude-a2", status: .signedOut))
        #expect(!model.canMakeDefault("claude-a2", status: .disabled))
        #expect(!model.canMakeDefault("claude-a1", status: .ready))
    }

    @Test func makingAnAccountTheDefaultShowsProgressThenWhatMovedAndReloads() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.state: ZeroSubDefaultFixture.state(defaults: ["claude-a1", "codex-a1"]),
            ZeroSubPlugin.Method.accountsDefault: ZeroSubDefaultFixture.summary(reopened: 2, deferred: 1),
        ])
        let model = makeModel(plugin)
        await model.readDefaults()

        // The call names only the account, and the row shows progress while the plugin reopens agents.
        await plugin.hold(ZeroSubPlugin.Method.accountsDefault)
        let changing = Task { await model.makeDefault(accountId: "claude-a2") }
        await waitFor(ZeroSubPlugin.Method.accountsDefault, in: plugin)
        #expect(model.accountChange("claude-a2")?.phase == .working)
        #expect(model.isWorking)
        #expect(model.accountChange("claude-a1") == nil)
        #expect(model.finishedCount == 0)

        // A second change while one runs sends nothing.
        await model.makeDefault(accountId: "codex-a2")
        let defaultCalls = await plugin.methods.filter { $0 == ZeroSubPlugin.Method.accountsDefault }
        #expect(defaultCalls.count == 1)

        await plugin.set(ZeroSubPlugin.Method.state, ZeroSubDefaultFixture.state(defaults: ["claude-a2", "codex-a1"]))
        await plugin.release()
        await changing.value

        #expect(await plugin.calls == [
            FakeZeroSubPlugin.Call(method: ZeroSubPlugin.Method.state, input: [:]),
            FakeZeroSubPlugin.Call(method: ZeroSubPlugin.Method.accountsDefault, input: ["accountId": .string("claude-a2")]),
            FakeZeroSubPlugin.Call(method: ZeroSubPlugin.Method.state, input: [:]),
        ])
        #expect(model.accountChange("claude-a2")?.phase == .done(ZeroSubReopenSummary(reopened: 2, deferred: 1)))
        #expect(model.isDefault("claude-a2"))
        #expect(!model.isDefault("claude-a1"))
        #expect(model.isDefault("codex-a1"))
        #expect(model.finishedCount == 1)
        #expect(!model.canMakeDefault("claude-a2", status: .ready))
        #expect(model.canMakeDefault("claude-a1", status: .ready))

        // The outcome shows for a while and then clears.
        await model.clearFinishedLater(accountId: "claude-a2")
        #expect(model.change == nil)
        await expectOnlyDefaultCalls(plugin)
    }

    @Test func aRefusalShowsThePluginsWordsAndStillReloads() async throws {
        let plugin = FakeZeroSubPlugin([ZeroSubPlugin.Method.state: ZeroSubDefaultFixture.state(defaults: ["claude-a1"])])
        await plugin.fail(ZeroSubPlugin.Method.accountsDefault, with: DaemonConnectionError.rpc(
            requestType: "plugin.rpc.invoke.request", code: nil,
            message: "Request failed: claude-a2 is disabled. Enable it before making it the default."))
        let model = makeModel(plugin)
        await model.readDefaults()

        await model.makeDefault(accountId: "claude-a2")
        #expect(model.accountChange("claude-a2")?.phase == .failed("claude-a2 is disabled. Enable it before making it the default."))
        #expect(model.isDefault("claude-a1"))
        #expect(model.finishedCount == 1)
        #expect(await plugin.methods.last == ZeroSubPlugin.Method.state)

        // A failure stays until dismissed; the wait that clears an outcome leaves it.
        await model.clearFinishedLater(accountId: "claude-a2")
        #expect(model.accountChange("claude-a2") != nil)
        model.dismiss(accountId: "claude-a2")
        #expect(model.change == nil)
        await expectOnlyDefaultCalls(plugin)
    }

    @Test func aCallTheDaemonCutOffStillShowsTheDefaultThePluginSet() async throws {
        // The plugin set the default and was still reopening agents when the daemon ended the call.
        let plugin = FakeZeroSubPlugin([ZeroSubPlugin.Method.state: ZeroSubDefaultFixture.state(defaults: ["claude-a2"])])
        await plugin.fail(ZeroSubPlugin.Method.accountsDefault, with: DaemonConnectionError.rpc(
            requestType: "plugin.rpc.invoke.request", code: "timeout", message: "Plugin request timed out"))
        let model = makeModel(plugin)

        await model.makeDefault(accountId: "claude-a2")
        #expect(model.accountChange("claude-a2")?.phase == .failed("Plugin request timed out"))
        #expect(model.isDefault("claude-a2"))
        #expect(!model.canMakeDefault("claude-a2", status: .ready))
        #expect(model.finishedCount == 1)
    }

    @Test func anOutcomeReplacedBeforeItsWaitEndsIsNotCleared() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.state: ZeroSubDefaultFixture.state(defaults: ["claude-a1"]),
            ZeroSubPlugin.Method.accountsDefault: ZeroSubDefaultFixture.summary(),
        ])
        let gate = AsyncStream<Void>.makeStream()
        let model = makeModel(plugin, sleep: { _ in for await _ in gate.stream { return } })
        await model.readDefaults()
        await model.makeDefault(accountId: "claude-a2")
        #expect(model.accountChange("claude-a2")?.phase == .done(ZeroSubReopenSummary()))

        let waiting = Task { await model.clearFinishedLater(accountId: "claude-a2") }
        await Task.yield()
        await plugin.fail(ZeroSubPlugin.Method.accountsDefault, with: HostStore.ActionError.rejected("no"))
        await model.makeDefault(accountId: "codex-a2")
        gate.continuation.yield()
        await waiting.value
        #expect(model.accountChange("codex-a2")?.phase == .failed(ZeroSubSignInModel.describe(HostStore.ActionError.rejected("no"))))
    }
}

/// Draws the default cell in a window that never shows, in each state a row can be in.
@MainActor @Suite(.timeLimit(.minutes(1))) struct ZeroSubDefaultCellDrawingTests {
    @Test func eachRowStateLaysOutWithoutChangingTheStore() async throws {
        let plugin = FakeZeroSubPlugin([
            ZeroSubPlugin.Method.state: ZeroSubDefaultFixture.state(defaults: ["claude-a2", "codex-a1"]),
            ZeroSubPlugin.Method.accountsDefault: ZeroSubDefaultFixture.summary(reopened: 2, deferred: 1, pending: 1, failed: 1),
        ])
        let model = ZeroSubDefaultModel(client: { ZeroSubDefaultClient(transport: plugin) }, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        await model.makeDefault(accountId: "claude-a2")
        let finished = model.finishedCount

        // The default with its outcome, a row that can become the default, a signed-out row and a disabled one.
        let rows: [(String, ZeroSubUsage.Account.Status)] = [("claude-a2", .ready), ("claude-a1", .limited),
                                                              ("codex-a1", .ready), ("codex-a2", .signedOut), ("codex-a3", .disabled)]
        let content = VStack(alignment: .leading, spacing: 8) {
            ForEach(rows, id: \.0) { id, status in
                ZeroSubDefaultCell(accountId: id, label: id, provider: "Claude", status: status)
            }
        }
        .environment(model)

        let window = offscreenWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 400), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: content)
        view.sizingOptions = []
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        window.contentView = view
        for _ in 0..<5 {
            view.layoutSubtreeIfNeeded()
            await Task.yield()
        }

        // Five rows of caption text and the outcome's four counts are far taller than one line.
        let drawn = NSHostingController(rootView: content).sizeThatFits(in: CGSize(width: 400, height: 2000))
        #expect(drawn.height > 100)
        #expect(model.accountChange("claude-a2")?.phase == .done(ZeroSubReopenSummary(reopened: 2, deferred: 1, pending: 1, failed: 1)))
        #expect(model.finishedCount == finished)
        window.contentView = nil
        window.close()
    }
}
